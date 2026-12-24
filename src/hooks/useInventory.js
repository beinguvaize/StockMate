import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase, restInsert, restUpdate, restRpc } from '../lib/supabase';
import useRefetchOnFocus from './useRefetchOnFocus';
import { fetchWithCache, readCacheThenRevalidate, queueFirst, queueAfterTransportFailure, upsertCachedRow, upsertCachedRows, isOfflineError, isElectron } from '../lib/offline/hookAdapter';
import { generateRef } from '../lib/utils';
import { createResendKeys, stockAdjustKey } from '../lib/resendKeys';
import { openMove, isUnconfirmedMove } from '../lib/vanStockMove';
import { fetchAllPages } from '../lib/fetchAllPages';
import { createLateCopyGuard } from '../lib/lateCopy';
import { realtimeEnabled } from '../lib/realtime';
import { isMissingRpc, singleAddSplit } from '../lib/bulkRows';
import { updateProductRow, rereadProducts } from '../lib/productUpdate';
import { readStockFor, mergeStock } from '../lib/stockRefresh';
import { caseName, caseRow, NAME_FIELDS } from '../lib/shopTextStyle';
import { useFreshness, useReadOwner, focusRefresh } from './useFreshness';
import { holdGate } from '../lib/moneyGate';
import { byName } from '../lib/recordMerge';
import { withStatus } from '../lib/serverReach';

// The lists this hook reads through the shared store (lib/tableStore.js).
// Keys equal the table names: every screen reads them with the same query.
const INVENTORY_KEYS = ['products', 'product_categories', 'inventory_balances', 'inventory_locations'];
const EMPTY = Object.freeze([]);

// Postgres `numeric` arrives as string over the wire (supabase-js preserves
// precision). Mixing those with JS math causes subtle bugs: `0 + "100"` is
// `"0100"` (string concat), `Math.min("10",5)` coerces but silently, and
// `.toFixed` on strings throws outright. Coerce once at the fetch boundary
// so every caller sees clean numbers.
// `mrp` and `discount` used to be in this list and are NOT columns on
// products -- nothing writes them and nothing ever has. The guard below
// skips absent keys, so they were harmless, but a coercion list is also a
// claim about what the table holds, and that claim was wrong. The three
// added here are real numeric columns that arrive as strings and are used
// in arithmetic: the two price tiers and the cess rate.
const NUMERIC_PRODUCT_COLS = [
  'costPrice', 'sellingPrice', 'stock', 'taxRate', 'min_margin',
  'wholesale_price', 'distributor_price', 'cess_rate',
];
const NUMERIC_BALANCE_COLS = ['quantity'];

const normalizeRow = (row, cols) => {
  if (!row || typeof row !== 'object') return row;
  const out = { ...row };
  for (const col of cols) {
    if (out[col] != null) out[col] = Number(out[col]);
  }
  return out;
};

export const useInventory = (tenantId) => {
  const [products, setProducts] = useState([]);
  const [productCategories, setProductCategories] = useState([]);
  const [inventoryBalances, setInventoryBalances] = useState([]);
  const [inventoryLocations, setInventoryLocations] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);

  const MAIN_WAREHOUSE_ID = 'MAIN-WH';
  const tabId = useRef(Math.random().toString(36).slice(2, 8));
  const initialLoadDone = useRef(false);
  const fetchRef = useRef(null);
  // Whose rows the lists hold. Until the current shop's rows land, the hook
  // hands out empty lists: a shop switch never shows another shop's rows.
  const [loadedFor, setLoadedFor] = useState(null);
  const tenantRef = useRef(tenantId);
  tenantRef.current = tenantId;
  const owner = useReadOwner();
  const [lateCopy] = useState(() => createLateCopyGuard());
  const freshness = useFreshness(tenantId, INVENTORY_KEYS);

  // `opts.reuse`: a screen opening may reuse rows already read (shared store).
  // Every other call -- after a save, realtime, Refresh -- reads the server.
  const fetchInventory = useCallback(async (opts) => {
    if (!tenantId) {
      setLoading(false);
      return;
    }
    const reuse = opts?.reuse === true;
    const mine = (fn) => (rows) => { if (tenantRef.current === tenantId) fn(rows); };
    const load = lateCopy.begin();
    const shared = (key, delta) => ({ key, tenantId, reuse, owner, delta: delta ? { client: supabase, ...delta } : null });

    setError(null);
    try {
      // Cache-first: read every table from IDB synchronously, render
      // immediately, then revalidate in the background. The
      // onRefresh callbacks update state when fresh server data arrives.
      const [cachedProds, cachedCats, cachedBals, cachedLocs] = await Promise.all([
        readCacheThenRevalidate(
          'products',
          // Paged, not a bare select. PostgREST stops at 1000 rows per request
          // (fetchAllPages.js), and this read had no .range() and no .limit() --
          // so a shop with more than 1000 SKUs got the first 1000 and nothing
          // said so. At the till that is not a short list: a scanned barcode for
          // product 1001 does not resolve, and the cashier is told the shop does
          // not stock something that is on the shelf in front of them.
          () => fetchAllPages(() => supabase.from('products').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'products' }),
          mine(load.server('products', (rows) => setProducts(rows.map(r => normalizeRow(r, NUMERIC_PRODUCT_COLS))))),
          shared('products', { keep: (r) => !r.deleted_at, compare: byName }),
        ),
        readCacheThenRevalidate(
          'product_categories',
          () => fetchAllPages(() => supabase.from('product_categories').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'product_categories' }),
          mine(load.server('product_categories', (rows) => setProductCategories(rows))),
          shared('product_categories'),
        ),
        readCacheThenRevalidate(
          'inventory_balances',
          // One row per product PER LOCATION, so this is the first read to pass
          // 1000 -- a 600-SKU shop with two stores is already over.
          () => fetchAllPages(() => supabase.from('inventory_balances').select('*').eq('tenant_id', tenantId), { label: 'inventory_balances' }),
          mine(load.server('inventory_balances', (rows) => setInventoryBalances(rows.map(r => normalizeRow(r, NUMERIC_BALANCE_COLS))))),
          shared('inventory_balances', {}),
        ),
        readCacheThenRevalidate(
          'inventory_locations',
          () => fetchAllPages(() => supabase.from('inventory_locations').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'inventory_locations' }),
          mine(load.server('inventory_locations', (rows) => setInventoryLocations(rows))),
          shared('inventory_locations', { keep: (r) => !r.deleted_at, compare: byName }),
        ),
      ]);

      if (tenantRef.current !== tenantId) return;   // the shop changed meanwhile
      load.copy('products', (rows) => setProducts(rows.map(r => normalizeRow(r, NUMERIC_PRODUCT_COLS))))(cachedProds);
      load.copy('product_categories', setProductCategories)(cachedCats);
      load.copy('inventory_balances', (rows) => setInventoryBalances(rows.map(r => normalizeRow(r, NUMERIC_BALANCE_COLS))))(cachedBals);
      load.copy('inventory_locations', setInventoryLocations)(cachedLocs);
      setLoadedFor(tenantId);
    } catch (err) {
      console.error("useInventory Fetch Error:", err);
      setError(err.message);
    } finally {
      setLoading(false);
      initialLoadDone.current = true;
    }
  }, [tenantId, owner, lateCopy]);

  fetchRef.current = fetchInventory;

  useEffect(() => {
    initialLoadDone.current = false;
    fetchRef.current?.({ reuse: true });
  }, [tenantId]);

  // Back to the tab after idle: on the web, one change check for every list
  // the probe covers (product_categories is read whole); desktop as before.
  const onFocus = useCallback(() => focusRefresh(tenantId, INVENTORY_KEYS, fetchInventory), [tenantId, fetchInventory]);
  useRefetchOnFocus(onFocus);

  // Auto-retry once after 4 s if initial fetch fails (handles DB cold-start)
  useEffect(() => {
    if (!error) return;
    const t = setTimeout(() => { fetchRef.current?.(); }, 4000);
    return () => clearTimeout(t);
  }, [error]);

  // ── Realtime — products + inventory_balances ──────────────────────────
  // Desktop is offline-first: no websocket; sync engine refreshes the cache.
  useEffect(() => {
    if (!tenantId || !realtimeEnabled('inventory')) return;
    const channel = supabase
      .channel(`inventory-realtime-${tenantId}-${tabId.current}`)
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'products',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'inventory_balances',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .subscribe();
    return () => { supabase.removeChannel(channel); };
  }, [tenantId]);

  const add = async (rawProduct) => {
    // The shop's Text style on the name-like columns, before the insert or
    // the offline queue entry (lib/shopTextStyle).
    const product = caseRow(rawProduct, NAME_FIELDS.products);
    const id = product.id || generateRef('PROD');
    const { created_at: _ca, updated_at: _ua, ...safeProduct } = product;
    const row = { ...safeProduct, id, tenant_id: tenantId };
    // Desktop offline-first: queue + cache immediately, never wait on network.
    if (isElectron()) {
      const q = await queueFirst({ table: 'products', type: 'insert', payload: row }, 'addProduct');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('products', row);
        setProducts(prev => [...prev, normalizeRow(row, NUMERIC_PRODUCT_COLS)]);
        return { data: row, error: null, queued: true };
      }
    }
    // Direct PostgREST insert — bypasses the supabase-js auth queue, which can
    // deadlock on a stuck token refresh and never fire the write at all
    // (observed: Save hung, zero network sent). restInsert always hits the wire.
    const { error } = await restInsert('products', row);
    if (!error) {
      fetchInventory().catch(e => console.error('add product refetch error:', e));
      return { data: row, error: null };
    }
    if (isOfflineError(error) && await queueAfterTransportFailure({ table: 'products', type: 'insert', payload: row }, 'addProduct')) {
      await upsertCachedRow('products', row);
      setProducts(prev => [...prev, normalizeRow(row, NUMERIC_PRODUCT_COLS)]);
      return { data: row, error: null, queued: true };
    }
    return { data: null, error };
  };

  // null = not tried yet; false = this database has no bulk_add_products
  // (production until its migration ships), so addWithOpeningStock is add.
  const serverAddRef = useRef(null);

  /**
   * The single Add item form. Creates the product through bulk_add_products
   * with one row, so the opening stock goes in through adjust_inventory_atomic
   * (inventory_balances row, movement, cost batch, recompute_product_cost)
   * rather than products.stock written from the browser; then the form's
   * other columns are written by an update (never stock or costPrice).
   *
   * Falls back to add(), exactly as before, when the function is absent
   * (PostgREST refuses before running anything), on the desktop app (its
   * offline queue replays inserts, not this call), or for a row outside the
   * function's rules (singleAddSplit). Other callers still use add().
   */
  const addWithOpeningStock = async (rawProduct) => {
    const product = caseRow(rawProduct, NAME_FIELDS.products);
    const id = product.id || generateRef('PROD');
    const split = singleAddSplit({ ...product, id, tenant_id: tenantId });
    if (isElectron() || serverAddRef.current === false || !split) return add({ ...product, id });

    const { data, error } = await restRpc('bulk_add_products', {
      p_tenant_id: tenantId,
      p_request_id: `ADD-${id}`,
      p_rows: [split.rpcRow],
    });
    if (error && isMissingRpc(error)) {
      serverAddRef.current = false;     // nothing ran; the old insert
      return add({ ...product, id });
    }
    serverAddRef.current = true;
    // A dropped answer may have committed: hand the error up as it is, so the
    // form says it could not be confirmed and offers a re-read.
    if (error) { console.error('[addProduct] bulk_add_products failed:', error); return { data: null, error }; }
    const st = (data?.rows || []).find((r) => r.id === id);
    if (!data?.ok || st?.status !== 'saved') {
      return { data: null, error: new Error(st?.reason || 'The shop refused the item and gave no reason.') };
    }
    const { error: upErr } = await restUpdate('products', split.rest, { id, tenant_id: tenantId }, { expectRow: true });
    fetchInventory().catch(e => console.error('add product refetch error:', e));
    if (upErr) {
      console.error('[addProduct] details update failed after create:', upErr);
      return { data: null, error: new Error(
        `The item was added with its opening stock, but its other details did not save (${upErr.message || upErr}). `
        + 'Open it and edit it to finish. Do not add it again.') };
    }
    return { data: { ...product, id, tenant_id: tenantId }, error: null };
  };

  // The product update path, unchanged; lib/productUpdate. `opts.refresh`
  // false skips the re-read after a save (Set GST rates re-reads once itself).
  const applyLocal = (id, safeUpdates) =>
    setProducts(prev => prev.map(p => p.id === id ? normalizeRow({ ...p, ...safeUpdates }, NUMERIC_PRODUCT_COLS) : p));
  const update = (id, updates, opts) => updateProductRow({
    tenantId, isElectron, restUpdate, isOfflineError, queueFirst, queueAfterTransportFailure, upsertCachedRow, applyLocal,
    refetch: fetchInventory,
  }, id, caseRow(updates, NAME_FIELDS.products), opts);

  // After a sale: the sold products' stock only (lib/stockRefresh.js). Never
  // throws; { ok:false } lets the caller fall back to the full read.
  const refreshStock = async (productIds = []) => {
    try {
      const res = await readStockFor({ client: supabase, tenantId, productIds });
      if (!res.ids.length) return { ok: true };
      const norm = { normProduct: (p) => normalizeRow(p, NUMERIC_PRODUCT_COLS), normBalance: (b) => normalizeRow(b, NUMERIC_BALANCE_COLS) };
      setProducts((prev) => mergeStock({ products: prev, balances: [] }, res, norm).products);
      setInventoryBalances((prev) => mergeStock({ products: [], balances: prev }, res, norm).balances);
      await upsertCachedRows('products', res.products.filter((p) => !p.deleted_at));
      await upsertCachedRows('inventory_balances', res.balances);
      return { ok: true };
    } catch (err) {
      console.error('[useInventory] stock re-read after a sale failed:', err);
      return { ok: false, error: err };
    }
  };

  // One re-read of the product list that reports failure instead of blanking it.
  const refreshProducts = () => rereadProducts({
    readAll: () => fetchAllPages(() => supabase.from('products').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'products' }),
    setRows: (rows) => setProducts(rows.map(r => normalizeRow(r, NUMERIC_PRODUCT_COLS))),
  });

  const remove = async (id) => {
    const { error } = await restUpdate('products', { deleted_at: new Date().toISOString() }, { id, tenant_id: tenantId });
    if (!error) fetchInventory().catch(e => console.error('remove product refetch error:', e));
    return { error };
  };

  // Setting a quantity from the number on screen waits while that number is a
  // saved copy (lib/moneyGate.js). The screens show the hold; this is the backstop.
  const stockGate = holdGate(freshness);

  // Adjustment op ids that outlive a failed try (lib/resendKeys): pressing
  // Save again for the same adjustment after an error resends the same id.
  const adjustKeysRef = useRef(null);
  if (!adjustKeysRef.current) adjustKeysRef.current = createResendKeys();

  const adjustStock = async (productId, delta, reason, locationId, unitCost) => {
    if (stockGate.held) return { error: stockGate.error, held: true };
    const opKey = stockAdjustKey({ productId, locationId, delta, reason, unitCost });
    // Legacy support for AppContext RPC call logic
    const cost = Number(unitCost);
    const rpcPayload = {
      p_product_id: productId,
      p_location_id: locationId ?? null,
      p_amount:      delta,
      p_reason:      reason,
      p_user_id:     null,
      p_tenant_id:   tenantId,
      // Manual stock-down must consume FIFO cost batches so qty_remaining
      // stays in step with physical stock (no-op on positive adjustments).
      p_consume_batches: true,
      // Manual stock-add with a known price → creates a real cost batch
      // (ignored on reductions / when left blank).
      p_unit_cost:   delta > 0 && Number.isFinite(cost) && cost > 0 ? cost : null,
      // One id per adjustment (20270105). The queued copy carries it, so an
      // outbox replay is applied once; and it is kept until the server confirms
      // or the entry is queued, so pressing Save again after an error whose
      // first try had in fact landed does not adjust the stock twice.
      p_op_id:       adjustKeysRef.current.take(opKey),
    };
    // Desktop offline-first: queue the RPC + optimistic stock bump.
    if (isElectron()) {
      const q = await queueFirst({ table: 'adjust_inventory_atomic', type: 'rpc', payload: rpcPayload }, 'adjustStock');
      if (q.stop) return q.stop;
      if (q.queued) {
        adjustKeysRef.current.done(opKey);   // the queue owns this id now
        setProducts(prev => prev.map(p =>
          p.id === productId ? { ...p, stock: (Number(p.stock) || 0) + delta } : p
        ));
        return { error: null, queued: true };
      }
    }
    const { error } = await restRpc('adjust_inventory_atomic', rpcPayload);
    if (!error) {
      adjustKeysRef.current.done(opKey);
      await fetchInventory();
      return { error: null };
    }
    if (isOfflineError(error) && await queueAfterTransportFailure({ table: 'adjust_inventory_atomic', type: 'rpc', payload: rpcPayload }, 'adjustStock')) {
      adjustKeysRef.current.done(opKey);     // the queue owns this id now
      setProducts(prev => prev.map(p =>
        p.id === productId ? { ...p, stock: (Number(p.stock) || 0) + delta } : p
      ));
      return { error: null, queued: true };
    }
    return { error };
  };

  // Move stock between two of the shop's locations.
  //
  // This called a function that did not exist -- not in production, not in dev,
  // not in any migration -- for as long as the hook has been here. Nothing ever
  // noticed because no screen called it; the first real call would have failed
  // with PGRST202. The function now exists (20261014_transfer_stock_between
  // _locations.sql) and refuses to overdraw the source, so the error from here
  // is worth showing rather than swallowing.
  //
  // `note` is what the user typed and becomes the reason on both movement_log
  // rows, which is the only record of WHY stock moved; `userId` is who did it.
  // Each move carries an id kept until the server answers (20270276), so pressing
  // Move stock again after a lost answer moves it once. `already: true` says the
  // first try had moved it and nothing moved this time.
  const moveKeysRef = useRef(null);
  if (!moveKeysRef.current) moveKeysRef.current = createResendKeys();
  const transferStock = async (productId, fromLocId, toLocId, quantity, { note, userId } = {}) => {
    if (stockGate.held) return { error: stockGate.error, held: true };
    const move = openMove(moveKeysRef.current, tenantId, { productId, fromLocId, toLocId, quantity });
    const { data, error } = withStatus(await supabase.rpc('transfer_inventory_atomic', {
      p_product_id: productId,
      p_from_location_id: fromLocId,
      p_to_location_id: toLocId,
      p_qty: quantity,
      p_tenant_id: tenantId,
      p_user_id: userId ?? null,
      p_note: note?.trim() ? note.trim() : null,
      p_op_id: move.id,
    }));
    if (error) {
      // Surfaced AND logged. A transfer that failed silently leaves the shop
      // believing stock is in a place it never reached.
      console.error('[useInventory] transfer_inventory_atomic failed:', error);
      move.failed(error);
      if (move.wasLost) error.lostBefore = true;
      return { error };
    }
    move.done();
    await fetchInventory();
    return data === false ? { error: null, already: true } : { error: null };
  };

  // ── Location (Branch) CRUD ────────────────────────────────────────────────
  // `type` defaults to WAREHOUSE, not BRANCH. inventory_locations_type_check
  // allows only WAREHOUSE and VEHICLE, so every call that took the old default
  // was rejected by the database -- there was no way to create the second
  // location a transfer needs.
  const addLocation = async ({ name, type = 'WAREHOUSE', address = '' }) => {
    const id = crypto.randomUUID();
    // Name and address in the shop's Text style (lib/shopTextStyle).
    const { data, error } = withStatus(await supabase
      .from('inventory_locations')
      .insert([{ id, name: caseName(name), type, address: caseName(address), tenant_id: tenantId }])
      .select()
      .single());
    if (!error) await fetchInventory();
    return { data, error };
  };

  const updateLocation = async ({ id, name, type, address }) => {
    const { error } = withStatus(await supabase
      .from('inventory_locations')
      .update({ name: caseName(name), type, address: caseName(address) })
      .eq('id', id)
      .eq('tenant_id', tenantId));
    if (!error) await fetchInventory();
    return { error };
  };

  const deleteLocation = async (id) => {
    const MAIN = '00000000-0000-0000-0000-000000000001';
    if (id === MAIN) return { error: new Error('Cannot delete main warehouse.') };
    const { error } = withStatus(await supabase
      .from('inventory_locations')
      .update({ deleted_at: new Date().toISOString() })
      .eq('id', id)
      .eq('tenant_id', tenantId));
    if (!error) await fetchInventory();
    return { error };
  };

  // `asIs`: a name already used on products (Settings, "Import all") is added
  // exactly as it is; a newly typed one takes the shop's Text style.
  const addProductCategory = async (rawName, { asIs = false } = {}) => {
    const name = asIs ? rawName : caseName(rawName);
    const { data: newCat, error } = withStatus(await supabase.from('product_categories').insert([{ name, tenant_id: tenantId }]).select().single());
    if (!error) await fetchInventory();
    return { data: newCat, error };
  };

  const updateProductCategory = async (cat) => {
    const { error } = withStatus(await supabase.from('product_categories').update({ name: caseName(cat.name) }).eq('id', cat.id).eq('tenant_id', tenantId));
    if (!error) await fetchInventory();
    return { error };
  };

  const deleteProductCategory = async (id) => {
    const { error } = withStatus(await supabase.from('product_categories').update({ deleted_at: new Date().toISOString() }).eq('id', id).eq('tenant_id', tenantId));
    if (!error) await fetchInventory();
    return { error };
  };

  const current = loadedFor === tenantId;
  return {
    products: current ? products : EMPTY,
    productCategories: current ? productCategories : EMPTY,
    inventoryBalances: current ? inventoryBalances : EMPTY,
    inventoryLocations: current ? inventoryLocations : EMPTY,
    // Saved copy / updating / refresh failed (hooks/useFreshness.js), and
    // whether adjusting or moving stock is held because of it.
    freshness,
    stockHold: stockGate,
    MAIN_WAREHOUSE_ID,
    loading, 
    error, 
    refetch: fetchInventory, 
    addProduct: add, 
    addProductWithOpeningStock: addWithOpeningStock,
    updateProduct: update, 
    // Writes the selling price and nothing else. The purchases screen gets
    // this, never updateProduct: cost belongs to recompute_product_cost.
    setSellingPrice: (id, sellingPrice) => update(id, { sellingPrice }),
    deleteProduct: remove,
    refreshProducts,
    refreshStock,
    adjustStock,
    transferStock,
    moveUnconfirmed: (productId, fromLocId, toLocId, quantity) =>
      isUnconfirmedMove(tenantId, { productId, fromLocId, toLocId, quantity }),
    addProductCategory,
    updateProductCategory,
    deleteProductCategory,
    addLocation,
    updateLocation,
    deleteLocation,
  };
};
