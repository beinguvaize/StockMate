// Estimates / Quotations — non-binding quotes that can convert into a sale.
// Mirrors invoice fields but never touches stock or payments. Status flow:
// DRAFT → SENT → ACCEPTED → CONVERTED (or REJECTED/EXPIRED).
import { useState, useEffect, useCallback } from 'react';
import { supabase, restInsert, restRpc } from '../lib/supabase';
import { invoiceOnlySaveResult } from '../lib/invoiceOnly';
import { normalizeNumericRows } from '../lib/numeric';
import { generateRef } from '../lib/utils';
import { isElectron, queueFirst, upsertCachedRow, readCacheThenRevalidate } from '../lib/offline/hookAdapter';
import { withStatus } from '../lib/serverReach';

const NUMERIC = ['taxable_amount','tax_total','cgst_amount','sgst_amount','igst_amount','discount_total','round_off','grand_total'];

export function useEstimates(tenantId) {
  const [estimates, setEstimates] = useState([]);
  const [loading, setLoading] = useState(true);

  const fetchAll = useCallback(async () => {
    if (!tenantId) { setLoading(false); return; }
    setLoading(true);
    const rows = await readCacheThenRevalidate(
      'estimates',
      () => supabase
        .from('estimates').select('*')
        .eq('tenant_id', tenantId).is('deleted_at', null)
        .order('created_at', { ascending: false }).limit(300),
      (fresh) => setEstimates(normalizeNumericRows(fresh, NUMERIC)),
    );
    setEstimates(normalizeNumericRows(rows || [], NUMERIC));
    setLoading(false);
  }, [tenantId]);

  useEffect(() => { fetchAll(); }, [fetchAll]);

  const nextNumber = () => {
    const yr = new Date().getFullYear();
    const n = estimates.length + 1;
    return `EST-${yr}-${String(n).padStart(4, '0')}`;
  };

  const create = async (est) => {
    // Was EST-<time> with no random part: two estimates in one millisecond
    // (or on two tills) shared an id.
    // The caller's id when it gives one (New document keeps one per form, so
    // a second press after an unclear answer is the same estimate).
    const id = est.id || generateRef('EST');
    const row = {
      id, tenant_id: tenantId,
      doc_type: est.doc_type || 'QUOTATION',
      estimate_number: est.estimate_number || nextNumber(),
      estimate_date: est.estimate_date || new Date().toISOString().slice(0, 10),
      valid_until: est.valid_until || null,
      client_id: est.client_id || null,
      client_name: est.client_name || null,
      client_gstin: est.client_gstin || null,
      client_address: est.client_address || null,
      client_phone: est.client_phone || null,
      place_of_supply: est.place_of_supply || null,
      is_interstate: !!est.is_interstate,
      items: est.items || [],
      taxable_amount: est.taxable_amount || 0,
      tax_total: est.tax_total || 0,
      cgst_amount: est.cgst_amount || 0,
      sgst_amount: est.sgst_amount || 0,
      igst_amount: est.igst_amount || 0,
      discount_total: est.discount_total || 0,
      round_off: est.round_off || 0,
      grand_total: est.grand_total || 0,
      status: est.status || 'DRAFT',
      notes: est.notes || null,
    };
    try {
      // Desktop offline-first: queue + cache; sync engine pushes later.
      if (isElectron()) {
        const q = await queueFirst({ table: 'estimates', type: 'insert', payload: row }, 'createEstimate');
        if (q.stop) return { ...q.stop, id };
        if (q.queued) {
          await upsertCachedRow('estimates', row);
          setEstimates(prev => normalizeNumericRows([row, ...prev], NUMERIC));
          return { error: null, id, queued: true };
        }
      }
      // restInsert (direct PostgREST, timeout-guarded) — supabase.from() can
      // hang under the auth-deadlock, leaving Save with no response.
      const { error } = await restInsert('estimates', row);
      if (!error) fetchAll(); // refresh in background — don't block Save
      return { error, id };
    } catch (e) {
      return { error: e, id };
    }
  };

  /**
   * "Invoice only" (doc_type MANUAL_INVOICE): saved by the server, which gives
   * the shop's next MB-0001 number (create_invoice_only, migration 20270177).
   * Never queued, on any platform: an invoice handed to a customer carries
   * its real number, so with no server the save fails and says so.
   * `id` is made once per document by the caller and sent again on a retry;
   * the server then answers with the row it already has (created: false).
   */
  const createInvoiceOnly = async (id, doc) => {
    const { data, error } = await restRpc('create_invoice_only', { p_id: id, p_doc: doc });
    const out = invoiceOnlySaveResult(id, data, error);
    if (!out.error) fetchAll(); // refresh in background — don't block Save
    return out;
  };

  const update = async (id, patch) => {
    try {
      if (isElectron()) {
        const q = await queueFirst({ table: 'estimates', type: 'update', payload: { ...patch, id } }, 'updateEstimate');
        if (q.stop) return q.stop;
        if (q.queued) {
          setEstimates(prev => prev.map(e => e.id === id ? { ...e, ...patch } : e));
          return { error: null, queued: true };
        }
      }
      const { error } = withStatus(await supabase.from('estimates')
        .update({ ...patch, updated_at: new Date().toISOString() })
        .eq('id', id).eq('tenant_id', tenantId));
      if (!error) await fetchAll();
      return { error };
    } catch (e) { return { error: e }; }
  };

  const setStatus = async (id, status, extra = {}) => {
    if (isElectron()) {
      const q = await queueFirst({ table: 'estimates', type: 'update', payload: { status, ...extra, id } }, 'setEstimateStatus');
      if (q.stop) return q.stop;
      if (q.queued) {
        setEstimates(prev => prev.map(e => e.id === id ? { ...e, status, ...extra } : e));
        return { error: null, queued: true };
      }
    }
    const { error } = withStatus(await supabase.from('estimates')
      .update({ status, updated_at: new Date().toISOString(), ...extra })
      .eq('id', id).eq('tenant_id', tenantId));
    if (!error) await fetchAll();
    return { error };
  };

  const remove = async (id) => {
    if (isElectron()) {
      const q = await queueFirst({ table: 'estimates', type: 'delete', payload: { id } }, 'removeEstimate');
      if (q.stop) return q.stop;
      if (q.queued) {
        setEstimates(prev => prev.filter(e => e.id !== id));
        return { error: null, queued: true };
      }
    }
    const { error } = withStatus(await supabase.from('estimates')
      .update({ deleted_at: new Date().toISOString() })
      .eq('id', id).eq('tenant_id', tenantId));
    if (!error) await fetchAll();
    return { error };
  };

  return { estimates, loading, refetch: fetchAll, nextNumber, create, createInvoiceOnly, update, setStatus, remove };
}
