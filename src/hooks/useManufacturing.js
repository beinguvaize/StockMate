import { useState, useEffect, useCallback } from 'react';
import { fetchWithCache } from '../lib/offline/hookAdapter';
import { supabase } from '../lib/supabase';
import { withStatus } from '../lib/serverReach';

/** PostgREST's answer when an RPC is not on this database yet. */
export const isMissingFunction = (error) =>
  error?.code === 'PGRST202' || /could not find the function/i.test(String(error?.message || ''));

/**
 * useManufacturing — BOM recipes + production orders + cost roll-up.
 */
export function useManufacturing(tenantId) {
  const [boms, setBoms]                   = useState([]);
  const [bomComponents, setBomComponents] = useState([]);
  const [orders, setOrders]               = useState([]);
  const [orderMaterials, setOrderMaterials] = useState([]);
  const [orderCosts, setOrderCosts]       = useState([]);
  const [loading, setLoading]             = useState(!!tenantId);
  const [error, setError]                 = useState(null);

  const fetchAll = useCallback(async () => {
    if (!tenantId) { return; }
    try {
      // Reads go through the offline cache on desktop. The cache holds whole
      // tables, so the tenant and soft-delete filters are re-applied here.
      const live = (rows) => (rows || [])
        .filter(r => r && r.tenant_id === tenantId && !r.deleted_at);

      const [b, bc, o, om, oc] = await Promise.all([
        fetchWithCache('bom', () => supabase.from('bom').select('*').eq('tenant_id', tenantId).is('deleted_at', null)),
        fetchWithCache('bom_components', () => supabase.from('bom_components').select('*').eq('tenant_id', tenantId).is('deleted_at', null)),
        fetchWithCache('production_orders', () => supabase.from('production_orders').select('*').eq('tenant_id', tenantId).is('deleted_at', null).order('created_at', { ascending: false })),
        fetchWithCache('production_order_materials', () => supabase.from('production_order_materials').select('*').eq('tenant_id', tenantId).is('deleted_at', null)),
        fetchWithCache('production_costs', () => supabase.from('production_costs').select('*').eq('tenant_id', tenantId).is('deleted_at', null)),
      ]);
      setBoms(live(b.data));
      setBomComponents(live(bc.data));
      setOrders(live(o.data).sort((x, y) =>
        String(y.created_at || '').localeCompare(String(x.created_at || ''))));
      setOrderMaterials(live(om.data));
      setOrderCosts(live(oc.data));
      setError(null);
    } catch (e) {
      // A failed read used to leave the lists empty, which reads as "no
      // orders yet". Keep the reason so the page can say it did not load.
      console.error('useManufacturing fetch error:', e);
      setError(e);
    } finally {
      setLoading(false);
    }
  }, [tenantId]);

  useEffect(() => { fetchAll(); }, [fetchAll]);

  // ── BOM ─────────────────────────────────────────────────────────────
  const createBom = async ({ finishedProductId, name, outputQty, components }) => {
    try {
      const { data: bom, error } = withStatus(await supabase.from('bom')
        .insert({ tenant_id: tenantId, finished_product_id: finishedProductId, name, output_qty: outputQty })
        .select().single());
      if (error) return { success: false, error };
      const rows = (components || [])
        .filter(c => c.productId && Number(c.quantity) > 0)
        .map(c => ({
          tenant_id: tenantId, bom_id: bom.id,
          raw_product_id: c.productId, quantity: Number(c.quantity),
          unit: c.unit === 'SECONDARY' ? 'SECONDARY' : 'BASE',
        }));
      if (rows.length) {
        const { error: ce } = withStatus(await supabase.from('bom_components').insert(rows));
        if (ce) return { success: false, error: ce };
      }
      await fetchAll();
      return { success: true };
    } catch (e) {
      return { success: false, error: e };
    }
  };

  // Deletes used to drop the server's answer; they now hand it back so the
  // confirm box can say why. The write itself is unchanged.
  const deleteBom = async (id) => {
    try {
      const { error } = withStatus(await supabase.from('bom').update({ deleted_at: new Date().toISOString() }).eq('id', id));
      if (error) return { success: false, error };
      await fetchAll();
      return { success: true };
    } catch (e) {
      return { success: false, error: e };
    }
  };

  // ── Production orders ───────────────────────────────────────────────
  const createProductionOrder = async ({ bomId, finishedProductId, qtyProduced, materials, costs, notes, productionDate }) => {
    try {
      const { data: order, error } = withStatus(await supabase.from('production_orders')
        .insert({
          tenant_id: tenantId, bom_id: bomId || null,
          finished_product_id: finishedProductId,
          qty_produced: Number(qtyProduced), notes: notes || null,
          ...(productionDate ? { production_date: productionDate } : {}),
        })
        .select().single());
      if (error) return { success: false, error };

      const matRows = (materials || [])
        .filter(m => m.productId && Number(m.quantity) > 0)
        .map(m => ({ tenant_id: tenantId, production_order_id: order.id, raw_product_id: m.productId, qty_consumed: Number(m.quantity) }));
      if (matRows.length) {
        const { error: me } = withStatus(await supabase.from('production_order_materials').insert(matRows));
        if (me) return { success: false, error: me };
      }

      const costRows = (costs || [])
        .filter(c => Number(c.amount) > 0)
        .map(c => ({ tenant_id: tenantId, production_order_id: order.id, cost_type: c.type || 'OTHER', label: c.label || null, amount: Number(c.amount) }));
      if (costRows.length) {
        const { error: ce } = withStatus(await supabase.from('production_costs').insert(costRows));
        if (ce) return { success: false, error: ce };
      }

      await fetchAll();
      return { success: true };
    } catch (e) {
      return { success: false, error: e };
    }
  };

  const completeOrder = async (orderId) => {
    try {
      const { data, error } = withStatus(await supabase.rpc('complete_production_order', {
        p_order_id: orderId, p_tenant_id: tenantId,
      }));
      if (error) return { success: false, error };
      if (data?.success === false) return { success: false, error: { message: data.error } };
      await fetchAll();
      return { success: true, ...data };
    } catch (e) {
      return { success: false, error: e };
    }
  };

  const deleteOrder = async (id) => {
    try {
      const { error } = withStatus(await supabase.from('production_orders').update({ deleted_at: new Date().toISOString() }).eq('id', id));
      if (error) return { success: false, error };
      await fetchAll();
      return { success: true };
    } catch (e) {
      return { success: false, error: e };
    }
  };

  // Wastage/yield: set the actual produced qty before completing. Never on a
  // completed order: another device may have completed it meanwhile, and its
  // cost and stock are for the quantity it had then.
  const setProducedQty = async (id, qty) => {
    try {
      const { error } = withStatus(await supabase.from('production_orders')
        .update({ qty_produced: Number(qty) }).eq('id', id).eq('tenant_id', tenantId).neq('status', 'COMPLETED'));
      if (!error) await fetchAll();
      return { error };
    } catch (e) {
      return { error: e };
    }
  };

  // Planned quantity on a draft: the server changes it AND rescales the saved
  // materials from the bill of materials (set_production_order_qty), in one
  // transaction. complete_production_order consumes those saved rows, so a
  // plain qty_produced update left a build edited from 10 to 4 taking 10
  // builds' worth of material. Until the function is on a database, PostgREST
  // answers PGRST202 and this falls back to the old update (materials not
  // rescaled), so the edit itself still works.
  const setPlannedQty = async (id, qty) => {
    try {
      const { data, error } = withStatus(await supabase.rpc('set_production_order_qty', {
        p_order_id: id, p_tenant_id: tenantId, p_qty: Number(qty),
      }));
      if (error && isMissingFunction(error)) return setProducedQty(id, qty);
      if (error) return { error };
      if (data?.success === false) return { error: { message: data.error } };
      await fetchAll();
      return { error: null, rescaled: data?.materials_rescaled ?? 0 };
    } catch (e) {
      return { error: e };
    }
  };

  return {
    boms, bomComponents, orders, orderMaterials, orderCosts, loading, error,
    refetch: fetchAll,
    createBom, deleteBom,
    createProductionOrder, completeOrder, deleteOrder, setProducedQty, setPlannedQty,
  };
}
