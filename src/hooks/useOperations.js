import { useState, useEffect, useCallback, useRef } from 'react';
import { fetchAllPages } from '../lib/fetchAllPages';
import { supabase } from '../lib/supabase';
import { normalizeNumericRows } from '../lib/numeric';
import { isElectron, fetchWithCache, readFromServer } from '../lib/offline/hookAdapter';
import { useOnReconnect } from './useNeedsInternet';
import { restRpc } from '../lib/supabase';
import { vanSaleParams } from '../lib/vanSale';
import { moveVanStock, stoppedVanMove } from '../lib/vanStockMove';
import { createResendKeys } from '../lib/resendKeys';
import { useAuth } from '../context/AuthContext';
import { realtimeEnabled } from '../lib/realtime';
import useRefetchOnFocus from './useRefetchOnFocus';
import { usePageRead } from './usePageRead';
import { caseRow, NAME_FIELDS } from '../lib/shopTextStyle';
import { withStatus } from '../lib/serverReach';
import { todayISOInAppTZ } from '../lib/utils';

const MOVEMENT_NUMERIC = ['quantity'];

/**
 * `deliveries: false` -- the screen reads routes and the movement log only
 * (the Dashboard): vehicles, pending delivery invoices and route stops are not
 * requested and stay []. Default: everything, as before.
 */
export const useOperations = (tenantId, { deliveries = true } = {}) => {
  const { currentUser } = useAuth();
  const [routes,           setRoutes]           = useState([]);
  const [routeStops,       setRouteStops]       = useState([]);
  const [movementLog,      setMovementLog]      = useState([]);
  // The movement log is online-only (tiers.js): read from the server and on
  // its own, so a miss shows on the one figure it feeds (the Dashboard's
  // Stock turnover, "Needs internet") and never takes the routes with it.
  const [movementError,    setMovementError]    = useState(null);
  const [movementLoading,  setMovementLoading]  = useState(true);
  const [vehicles,         setVehicles]         = useState([]);
  const [deliveryInvoices, setDeliveryInvoices] = useState([]);
  // { tenantId, ok }: how the last read of the routes went. An empty list is
  // "no routes" only when the server said so.
  const [routesRead, setRoutesRead] = useState(null);
  const [loading, setLoading] = useState(true);
  const [error,   setError]   = useState(null);
  const tabId = useRef(Math.random().toString(36).slice(2, 8));
  const initialLoadDone = useRef(false);
  const fetchRef = useRef(null);

  // Never throws: a miss is kept in movementError (logged, with its reason).
  const fetchMovements = useCallback(async () => {
    if (!tenantId) { setMovementLoading(false); return; }
    setMovementLoading(true);
    try {
      const rows = await readFromServer('movement_log', () =>
        supabase.from('movement_log').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('date', { ascending: false }).limit(200));
      const mine = (rows || []).filter(r => r && r.tenant_id === tenantId)
        .sort((a, b) => String(b.date || '').localeCompare(String(a.date || ''))).slice(0, 200);
      setMovementLog(normalizeNumericRows(mine, MOVEMENT_NUMERIC));
      setMovementError(null);
    } catch (err) {
      console.error('[operations] movement log read failed:', err);
      setMovementError(err);
    } finally {
      setMovementLoading(false);
    }
  }, [tenantId]);

  // The internet came back: the movement log is read again by itself.
  useOnReconnect(() => { if (movementError) fetchMovements(); });

  const fetchOperationsData = useCallback(async () => {
    if (!tenantId) { setLoading(false); return; }
    if (!initialLoadDone.current) setLoading(true);
    try {
      // Reads go through the offline cache on desktop. Only this block: the
      // other selects in this hook are lookups inside write paths, which
      // genuinely need the server.
      //
      // The cache holds whole tables, so the filters and ordering the queries
      // applied server-side are re-applied to whatever comes back.
      const mine = (rows) => (rows || []).filter(r => r && r.tenant_id === tenantId);
      const byDateDesc = (a, b) => String(b.date || '').localeCompare(String(a.date || ''));

      const none = Promise.resolve({ data: [] });
      const movements = fetchMovements();
      const [rtRes, vhRes, invRes, stRes] = await Promise.all([
        fetchWithCache('routes', () =>
          supabase.from('routes').select('*').eq('tenant_id', tenantId).order('date', { ascending: false })),
        !deliveries ? none : fetchWithCache('vehicles', () =>
          supabase.from('vehicles').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name')),
        !deliveries ? none : fetchWithCache('invoices', () => fetchAllPages(() =>
          supabase.from('invoices')
            // tenant_id is fetched because mine() filters on it. Without it every
            // row compares undefined and the delivery list comes back empty.
            .select('id, tenant_id, invoice_number, client_name, client_id, grand_total, paid_amount, payment_status, items, delivery_status, delivery_required, vehicle_route_id, delivery_address, delivery_zone, delivery_date, delivery_notes, delivery_fee, created_at')
            .is('deleted_at', null)   // a deleted invoice is not a delivery
            .eq('tenant_id', tenantId)
            .eq('delivery_required', true)
            .in('delivery_status', ['PENDING', 'IN_TRANSIT'])
            .order('created_at', { ascending: false }).order('id'), { label: 'invoices (deliveries)' })),
        !deliveries ? none : fetchWithCache('route_stops', () =>
          supabase.from('route_stops').select('*').eq('tenant_id', tenantId).order('sequence')),
      ]);

      const rtData  = mine(rtRes.data).sort(byDateDesc);
      const vhData  = mine(vhRes.data).filter(v => !v.deleted_at)
        .sort((a, b) => String(a.name || '').localeCompare(String(b.name || '')));
      // Same predicate the query carried: a delivery still to be made.
      const invData = mine(invRes.data)
        .filter(i => i.delivery_required === true &&
                     ['PENDING', 'IN_TRANSIT'].includes(i.delivery_status))
        .sort((a, b) => String(b.created_at || '').localeCompare(String(a.created_at || '')));
      const stData  = mine(stRes.data)
        .sort((a, b) => (Number(a.sequence) || 0) - (Number(b.sequence) || 0));

      setRoutes(rtData);
      setRoutesRead({ tenantId, ok: !rtRes.error });
      setVehicles(vhData);
      setDeliveryInvoices(invData);
      setRouteStops(stData);
      await movements;
    } catch (err) {
      console.error('useOperations Fetch Error:', err);
      setError(err.message);
      setRoutesRead({ tenantId, ok: false });
    } finally {
      setLoading(false);
      initialLoadDone.current = true;
    }
  }, [tenantId, deliveries, fetchMovements]);

  fetchRef.current = fetchOperationsData;

  useEffect(() => { initialLoadDone.current = false; fetchRef.current?.(); }, [tenantId]);

  // The dispatch board no longer holds a realtime channel on most surfaces
  // (src/lib/realtime.js), so a return to the tab is what brings it current.
  useRefetchOnFocus(fetchOperationsData);
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(fetchOperationsData, { loading, error, enabled: !!tenantId });

  // ── Realtime subscriptions ───────────────────────────────────────────
  // Re-fetch whenever routes, route_stops, or inventory_balances change.
  // Critical for live dispatch board: manager sees stop updates from driver
  // instantly without manual refresh.
  useEffect(() => {
    if (!tenantId || !realtimeEnabled('operations')) return;

    const channel = supabase
      .channel(`ops-realtime-${tenantId}-${tabId.current}`)
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'routes',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'route_stops',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'inventory_balances',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .on('postgres_changes', {
        event: 'UPDATE', schema: 'public', table: 'invoices',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .subscribe();

    return () => { supabase.removeChannel(channel); };
  }, [tenantId]);

  // ── Vehicles ────────────────────────────────────────────────────────
  const addVehicle = async (rawVehicle) => {
    const vehicle = caseRow(rawVehicle, NAME_FIELDS.vehicles);
    const id = crypto.randomUUID();
    const { error } = withStatus(await supabase.from('vehicles').insert({ id, ...vehicle, tenant_id: tenantId }));
    if (!error) await fetchOperationsData();
    return { success: !error, error };
  };

  const updateVehicle = async (vehicle) => {
    const { id, ...data } = caseRow(vehicle, NAME_FIELDS.vehicles);
    const { error } = withStatus(await supabase.from('vehicles').update(data).eq('id', id).eq('tenant_id', tenantId));
    if (!error) await fetchOperationsData();
    return { success: !error, error };
  };

  const deleteVehicle = async (id) => {
    const { error } = withStatus(await supabase.from('vehicles').update({ deleted_at: new Date().toISOString() }).eq('id', id).eq('tenant_id', tenantId));
    if (!error) await fetchOperationsData();
    return { success: !error, error };
  };

  // ── Dispatch ─────────────────────────────────────────────────────────
  const dispatchRoute = async (routeData) => {
    try {
    // 1. Create route via RPC
    const { data: rpcData, error: rpcErr } = withStatus(await supabase.rpc('dispatch_vehicle_route', {
      p_vehicle_id:      routeData.vehicleId,
      p_driver_id:       routeData.driverId,
      p_location:        routeData.location,
      p_odometer:        routeData.initialOdometer,
      p_assigned_orders: routeData.assignedOrders,
      p_loaded_stock:    routeData.loadedStock,
      p_tenant_id:       tenantId,
      p_target_amount:   routeData.targetAmount || 0,
    }));
    if (rpcErr) return { success: false, error: rpcErr };

    const routeId = rpcData;
    // Stops + IN_TRANSIT invoice updates handled inside dispatch_vehicle_route RPC (SECURITY DEFINER)

    // Lock opening stock snapshot for vehicle ledger
    try {
      await supabase.rpc('lock_van_opening_stock', {
        p_vehicle_id: routeData.vehicleId,
        p_route_id:   routeId,
        p_tenant_id:  tenantId,
      });
    } catch (lockErr) {
      console.warn('lock_van_opening_stock warn (non-fatal):', lockErr);
    }

    await fetchOperationsData();
    return { success: true, error: null };
    } catch (err) {
      console.error('dispatchRoute threw:', err);
      return { success: false, error: err };
    }
  };

  // ── Stop status update ───────────────────────────────────────────────
  const updateStopStatus = async (stopId, status, { notes, cashCollected, visitedAt } = {}) => {
    const updates = {
      status,
      visited_at:     visitedAt || new Date().toISOString(),
      notes:          notes          ?? undefined,
      cash_collected: cashCollected  ?? undefined,
    };
    // Remove undefined keys
    Object.keys(updates).forEach(k => updates[k] === undefined && delete updates[k]);

    const { error } = withStatus(await supabase
      .from('route_stops')
      .update(updates)
      .eq('id', stopId)
      .eq('tenant_id', tenantId));

    // If delivered/no-sale, also update invoice delivery_status
    if (!error) {
      const stop = routeStops.find(s => s.id === stopId);
      if (stop?.invoice_id) {
        const invStatus = status === 'DELIVERED' ? 'DELIVERED'
                        : status === 'NO_SALE'   ? 'PENDING'   // put back to pending
                        : 'IN_TRANSIT';
        await supabase.from('invoices')
          .update({ delivery_status: invStatus })
          .eq('id', stop.invoice_id)
          .eq('tenant_id', tenantId);
      }
      await fetchOperationsData();
    }
    return { success: !error, error };
  };

  // ── Reconcile ────────────────────────────────────────────────────────
  const reconcileRoute = async (routeId, finalOdometer, returnedStock, actualCash) => {
    const { error: rpcErr } = withStatus(await supabase.rpc('reconcile_vehicle_route', {
      p_route_id:       routeId,
      p_final_odometer: finalOdometer,
      p_returned_stock: returnedStock,
      p_actual_cash:    actualCash,
      p_tenant_id:      tenantId,
    }));
    if (rpcErr) return { success: false, error: rpcErr };

    // Mark any remaining PENDING/IN_TRANSIT stops as CLOSED
    const stopsForRoute = routeStops.filter(s => s.route_id === routeId);
    const openStopIds   = stopsForRoute
      .filter(s => s.status === 'PENDING' || s.status === 'IN_TRANSIT')
      .map(s => s.id);

    if (openStopIds.length > 0) {
      await supabase.from('route_stops')
        .update({ status: 'CLOSED' })
        .in('id', openStopIds)
        .eq('tenant_id', tenantId);
    }

    // Mark DELIVERED stops' invoices as DELIVERED
    const deliveredInvIds = stopsForRoute
      .filter(s => s.status === 'DELIVERED')
      .map(s => s.invoice_id)
      .filter(Boolean);

    if (deliveredInvIds.length > 0) {
      await supabase.from('invoices')
        .update({ delivery_status: 'DELIVERED' })
        .in('id', deliveredInvIds)
        .eq('tenant_id', tenantId);
    }

    await fetchOperationsData();
    return { success: true, error: null };
  };

  // ── Van Sale ─────────────────────────────────────────────────────────
  // Records a direct cash/credit sale made from vehicle inventory.
  // vehicleLocId: inventory_locations.id for the vehicle (caller resolves it)
  //
  // This used to INSERT the sales row straight from the client and then adjust
  // the vehicle's stock separately. Three things were wrong with that:
  //
  //   * No COGS. process_sale is what walks the FIFO batches and sets
  //     totalCogs; a sale inserted around it recorded cost ZERO, so every van
  //     sale showed the full sale value as profit.
  //   * No batch consumption, so the batches those goods came out of were
  //     never drawn down and later sales costed against stock already sold.
  //   * The line objects were keyed `productId`, while everything server-side
  //     reads `id` — so the derived sale_items rows came out with a null
  //     product, and after the blob stops being written they would not exist
  //     at all.
  //
  // Money logic belongs server-side. Passing the vehicle location makes
  // process_sale mark it VAN_SALE, deduct from that location, walk the
  // batches and write the movement log itself -- which is why the separate
  // adjust_inventory_atomic loop is gone rather than kept alongside: it would
  // have deducted the same units a second time.
  const recordVanSale = async (routeId, vehicleLocId, { clientId, items, totalAmount, paymentMethod }) => {
    if (!currentUser?.id) return { success: false, error: new Error('recordVanSale: not authenticated') };
    const today = todayISOInAppTZ();   // the shop's day, not UTC's

    // The chosen client and, for CREDIT, PENDING with nothing paid -- the same
    // values the phone's van sale sends. See lib/vanSale.js.
    const built = vanSaleParams({
      saleId: crypto.randomUUID(), clientId, items, totalAmount, paymentMethod,
      date: today, userId: currentUser.id, tenantId, vehicleLocId, routeId,
    });
    if (built.error) return { success: false, error: built.error };

    const { error: rpcError } = await restRpc('process_sale', built.params);
    if (rpcError) {
      console.error('recordVanSale process_sale error:', rpcError);
      return { success: false, error: rpcError };
    }

    await fetchOperationsData();
    return { success: true, error: null };
  };

  // Moves each line with transfer_inventory_atomic. The ids outlive a failed
  // try, so a line sent again after a lost answer moves once (vanStockMove).
  const moveKeysRef = useRef(null);
  if (!moveKeysRef.current) moveKeysRef.current = createResendKeys();
  const moveStock = (way, items, fromLocId, toLocId, note) =>
    moveVanStock(async (name, params) => withStatus(await supabase.rpc(name, params)), moveKeysRef.current, {
      items, fromLocId, toLocId, tenantId, userId: currentUser?.id || null, note, way,
    });

  // Said without the server's own words: they can read as "may have moved"
  // (transferOutcome), and here nothing was sent.
  const placeNotRead = (whose, err, way, items) => {
    console.error(`[van stock] the ${whose} stock place could not be read`, err);
    return stoppedVanMove(tenantId, way, items, `The ${whose} stock place could not be read, so nothing was moved. Try again.`);
  };

  // ── Load Van (Warehouse → Vehicle inventory transfer) ─────────────────
  // items: [{ productId, quantity }]
  // Returns { success, transferred, errors, unconfirmed?, already? }
  const loadVan = async (vehicleId, items) => {
    const way = `load:${vehicleId}`;
    // 1. Ensure vehicle has an inventory_locations row (create if missing)
    const readVanPlace = () => supabase
      .from('inventory_locations')
      .select('id').is('deleted_at', null)
      .eq('tenant_id', tenantId)
      .eq('type', 'VEHICLE')
      .eq('reference_id', vehicleId)
      .order('created_at', { ascending: true })   // as vehicleLocOf picks it
      .order('id', { ascending: true })
      .limit(1);
    const { data: locRows, error: locReadErr } = await readVanPlace();

    // Not read is not "has none": a second place would split the van's stock in two.
    if (locReadErr) return placeNotRead("van's", locReadErr, way, items);
    let vehicleLocId = locRows?.[0]?.id;

    if (!vehicleLocId) {
      const { data: newLoc, error: locErr } = withStatus(await supabase
        .from('inventory_locations')
        .insert({ type: 'VEHICLE', reference_id: vehicleId, name: `Van – ${vehicleId}`, tenant_id: tenantId })
        .select('id')
        .single());
      if (locErr?.hint === 'VAN_PLACE_EXISTS') {   // made elsewhere since the read above (20270281): use that one
        const { data: madeRows, error: madeErr } = await readVanPlace();
        if (madeErr || !madeRows?.[0]) return placeNotRead("van's", madeErr, way, items);
        vehicleLocId = madeRows[0].id;
      } else if (locErr) {
        return { success: false, transferred: 0, errors: [locErr.message] };
      } else {
        vehicleLocId = newLoc.id;
      }
    }

    // 2. Find warehouse location (MAIN-WH or first WAREHOUSE type)
    let { data: whRows, error: whReadErr } = await supabase
      .from('inventory_locations')
      .select('id').is('deleted_at', null)
      .eq('tenant_id', tenantId)
      .eq('type', 'WAREHOUSE')
      .order('created_at', { ascending: true })
      .order('id', { ascending: true })   // two made in the same moment: always the same one
      .limit(1);

    if (whReadErr) return placeNotRead("warehouse's", whReadErr, way, items);
    const warehouseLocId = whRows?.[0]?.id;
    if (!warehouseLocId) return { success: false, transferred: 0, errors: ['No warehouse location found'] };

    // 3. One server call per product: transfer_inventory_atomic takes it out
    //    of the warehouse and puts it on the van in a single transaction,
    //    locks the source row, and refuses (TRANSFER_SHORT) instead of
    //    clamping the warehouse at zero. It replaces two browser-side
    //    adjust_inventory_atomic calls whose "rollback" was itself an
    //    unchecked third write. Errors keep the 'Deduct error (<id>): …'
    //    shape that vehiclesView.transferOutcome reads per line.
    const moved = await moveStock(way, items, warehouseLocId, vehicleLocId, `Van load to vehicle ${vehicleId}`);
    await fetchOperationsData();
    return { success: moved.errors.length === 0, ...moved };
  };

  // ── Unload Van (Vehicle → Warehouse inventory transfer) ───────────────
  // Reverse of loadVan. items: [{ productId, quantity }]
  const unloadVan = async (vehicleId, items) => {
    const way = `unload:${vehicleId}`;
    // 1. Vehicle location
    const { data: locRows, error: locReadErr } = await supabase
      .from('inventory_locations')
      .select('id').is('deleted_at', null)
      .eq('tenant_id', tenantId)
      .eq('type', 'VEHICLE')
      .eq('reference_id', vehicleId)
      .order('created_at', { ascending: true })   // as vehicleLocOf picks it
      .order('id', { ascending: true })
      .limit(1);
    if (locReadErr) return placeNotRead("van's", locReadErr, way, items);
    const vehicleLocId = locRows?.[0]?.id;
    if (!vehicleLocId) return { success: false, transferred: 0, errors: ['Vehicle has no stock location'] };

    // 2. Warehouse location
    const { data: whRows, error: whReadErr } = await supabase
      .from('inventory_locations')
      .select('id').is('deleted_at', null)
      .eq('tenant_id', tenantId)
      .eq('type', 'WAREHOUSE')
      .order('created_at', { ascending: true })
      .order('id', { ascending: true })   // two made in the same moment: always the same one
      .limit(1);
    if (whReadErr) return placeNotRead("warehouse's", whReadErr, way, items);
    const warehouseLocId = whRows?.[0]?.id;
    if (!warehouseLocId) return { success: false, transferred: 0, errors: ['No warehouse location found'] };

    // 3. One atomic server transfer per product (see loadVan).
    const moved = await moveStock(way, items, vehicleLocId, warehouseLocId, `Van unload from vehicle ${vehicleId}`);
    await fetchOperationsData();
    return { success: moved.errors.length === 0, ...moved };
  };

  // ── Failed Delivery ────────────────────────────────────────────────────
  // Marks an invoice as FAILED, stores reason, resets to PENDING for re-queue.
  const markFailedDelivery = async (invoiceId, reason) => {
    const { error } = withStatus(await supabase
      .from('invoices')
      .update({
        delivery_status:          'PENDING',          // re-queue for next dispatch
        failed_delivery_reason:   reason || 'Customer unavailable',
        vehicle_route_id:         null,               // detach from current route
      })
      .eq('id', invoiceId)
      .eq('tenant_id', tenantId));
    if (!error) await fetchOperationsData();
    return { success: !error, error };
  };

  // ── Proof of Delivery ──────────────────────────────────────────────────
  const markDeliveredWithProof = async (invoiceId, proof) => {
    const { error } = withStatus(await supabase
      .from('invoices')
      .update({
        delivery_status:  'DELIVERED',
        delivery_proof:   proof || 'Confirmed by driver',
      })
      .eq('id', invoiceId)
      .eq('tenant_id', tenantId));
    if (!error) await fetchOperationsData();
    return { success: !error, error };
  };

  return {
    routes,
    routesAnswer: !tenantId || routesRead?.tenantId !== tenantId ? 'waiting' : routesRead.ok ? 'answered' : 'failed',
    routeStops,
    movementLog,
    movementError,
    movementLoading,
    refetchMovements: fetchMovements,
    vehicles,
    deliveryInvoices,
    loading,
    error,
    refetch: fetchOperationsData,
    addVehicle,
    updateVehicle,
    deleteVehicle,
    dispatchRoute,
    reconcileRoute,
    updateStopStatus,
    recordVanSale,
    loadVan,
    unloadVan,
    markFailedDelivery,
    markDeliveredWithProof,
  };
};
