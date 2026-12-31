/**
 * The sales area's records -- sales, clients, invoices, returns -- and how they
 * are kept fresh without re-downloading all of them.
 *
 *   loadAll()         the full read, exactly as before: on open, on a manual
 *                     refresh, and on the first focus of a new day.
 *   refreshRecords()  after THIS tab saved something: read back just the
 *                     records it touched (one sale with its lines, its invoice,
 *                     its client), so totals, totalCogs, paid amounts, status
 *                     and invoice_id are the server's, never the screen's own
 *                     guess.
 *   onRealtime()      another till's change: batched for a moment, then one
 *                     `id=in.(...)` read per table. Echoes of this tab's own
 *                     writes are skipped.
 *   refreshChanged()  back to the tab after 30 s: rows with updated_at past the
 *                     last read (less an overlap), not the whole tables.
 *
 * Every table here has a maintained updated_at (trg_set_updated_at, applied to
 * every public table in 20260521_phase0_sync_readiness.sql) and is
 * soft-deleted, EXCEPT sales_returns: reverse_sales_return hard-deletes the
 * row, which no `updated_at >` read can ever see. So returns are re-read whole
 * on focus. It is one small request, the same count an incremental read costs.
 *
 * A hard delete or a row inserted with a client-supplied, older updated_at is
 * the gap an incremental read cannot close; the full read on the first focus of
 * each day and on every manual refresh is what closes it.
 *
 * React-free so it can be tested with a fake transport (salesStore.test.js);
 * hooks/useSales.js is the thin wrapper.
 */
import { hydrateSale, hydrateInvoicesFromSales, SALE_ITEMS_EMBED } from './saleLines.js';
import { fetchAllPages } from './fetchAllPages.js';
import { fetchIdsThenRows } from './fetchIdsThenRows.js';
import { isTransportFailure } from './writeOutcome.js';
import { createLateCopyGuard } from './lateCopy.js';
import { decide } from './syncProbe.js';
import {
  mergeRecords, advanceWatermark, sinceWatermark, createIdBatcher, createRecentWrites,
  byCreatedDesc, byCreatedDescNullsFirst, byDateDesc, byName, WATERMARK_OVERLAP_MS,
} from './recordMerge.js';

// Postgres `numeric` -> JS string over the wire. Coerce on fetch so downstream
// `reduce(sum + x, 0)` doesn't string-concat and `.toFixed` doesn't throw.
export const NUMERIC_SALE_COLS = ['totalAmount', 'subtotal', 'tax', 'discount', 'totalCogs', 'paidAmount'];
export const NUMERIC_CLIENT_COLS = ['outstanding_balance', 'credit_limit'];
export const NUMERIC_INVOICE_COLS = ['amount', 'grand_total', 'taxable_amount', 'tax_total', 'discount_total', 'cgst_amount', 'sgst_amount', 'igst_amount', 'round_off', 'paid_amount'];

// Every sales column EXCEPT the items JSONB. See hooks/useSales.js for why the
// lean screens use it and why desktop never does.
export const SALE_LEAN_COLS = '"id", "shopId", "customerInfo", "paymentMethod", "paymentStatus", "routeId", "subtotal", "discount", "tax", "totalAmount", "totalCogs", "date", "salesRepId", "bookedBy", "status", "scheduledDate", "deliveredBy", "note", "paidAmount", "lastPaymentDate", "created_at", "payment_type", "is_seed", "vehicleId", "tenant_id", "delivery_method", "fulfillment_status", "sale_type", "route_id", "invoice_id", "place_of_supply", "billing_address", "shipping_address", "terms_id", "eway_bill_number", "transport_name", "vehicle_number", "lr_number", "tds_amount", "tcs_amount", "round_off", "is_pos", "cashier_id", "updated_at", "deleted_at", "source_app", "voided_at", "void_reason", "location_id", "amount_received", "gst_after_discount"';

export const REALTIME_BATCH_MS = 400;

export const normalizeRow = (row, cols) => {
  if (!row || typeof row !== 'object') return row;
  const out = { ...row };
  for (const col of cols) {
    if (out[col] != null) out[col] = Number(out[col]);
  }
  return out;
};

const prepSale = (r) => normalizeRow(hydrateSale(r), NUMERIC_SALE_COLS);
const prepClient = (r) => normalizeRow(r, NUMERIC_CLIENT_COLS);
const prepInvoice = (r) => normalizeRow(r, NUMERIC_INVOICE_COLS);
const uniq = (xs) => [...new Set((xs || []).filter((x) => x != null && x !== '' && x !== 'WALKIN'))];

/**
 * @param {object} deps
 * @param {object} deps.client             a supabase-js client
 * @param {string} deps.tenantId
 * @param {boolean} [deps.lean]            totals-only screens (web)
 * @param {boolean} [deps.electron]        bills from the device copy (desktop, or a
 *                                         local-first web shop): keeps the full row
 *                                         (shared cache), no web probe
 * @param {Function} deps.readCacheThenRevalidate  offline/hookAdapter's, injected
 * @param {{ put: Function, remove: Function }} [deps.cache]  local-first cache merge
 * @param {(versions: object[]) => Promise<Map>} [deps.billsHeld]  offline/cache's: bills this
 *                                         device already has whole. Given by a lean
 *                                         screen (the Dashboard) on a local-first shop
 * @param {() => string} [deps.today]      the shop's calendar day (daily reconcile)
 * @param {object} [deps.owner]            this screen, for the shared read store (web)
 * @param {object} [deps.probe]            lib/syncProbe createProbeBatcher (web): a
 *                                         return to the tab asks it first and reads
 *                                         only the lists that moved
 * @param {(restoredAt) => Promise<boolean>} [deps.learnRestore]  true = the shop was restored
 */
export function createSalesStore({
  client, tenantId, lean = false, electron = false,
  readCacheThenRevalidate, cache = { put: async () => {}, remove: async () => {} }, billsHeld = null,
  today = () => new Date().toISOString().slice(0, 10),
  now = () => Date.now(),
  owner = null, probe = null, learnRestore = async () => false,
  batchMs = REALTIME_BATCH_MS,
  setTimer, clearTimer,
} = {}) {
  let state = {
    sales: [], clients: [], invoices: [], salesReturns: [],
    loading: true, error: null, stale: null,
  };
  const listeners = new Set();
  let disposed = false;
  const marks = { sales: null, invoices: null, clients: null };
  let lastFullDay = null;
  let fullInflight = null;
  // Rows this tab made (a bill, its waiting invoice, the client's balance),
  // numbered. A read that BEGAN before a row was made is older than it: the
  // device's copy may still show, and the server's answer may leave the bill
  // out although it has been sent since. { list -> Map(id -> { row, n }) }
  const made = { clients: new Map(), sales: new Map(), invoices: new Map() };
  let madeN = 0;
  const madeSince = (key, n) => [...made[key].values()].filter((m) => m.n > n).map((m) => m.row);
  const lateCopy = createLateCopyGuard({ enabled: () => electron });
  const recent = createRecentWrites({ now });
  // Rows this tab saved and read back. A full read that STARTED before the save
  // finishes after it without the row; these are put back over it.
  const ownRows = new Map(); // table -> Map(id -> { row, at })
  const OWN_ROW_TTL_MS = 2 * 60_000;

  // The full row with its lines nested (every screen but the lean ones).
  const nested = !(lean && !electron);
  const saleSelect = nested ? `*, ${SALE_ITEMS_EMBED}` : SALE_LEAN_COLS;

  const set = (patch) => {
    if (disposed) return;
    state = { ...state, ...patch };
    for (const fn of listeners) { try { fn(state); } catch (err) { console.error('[salesStore] listener failed:', err); } }
  };

  const keepOwn = (table, rows) => {
    if (!ownRows.has(table)) ownRows.set(table, new Map());
    const m = ownRows.get(table);
    const t = now();
    for (const r of rows) if (r?.id) m.set(r.id, { row: r, at: t });
  };
  // A deleted row is not put back: Refresh used to bring a bill deleted here
  // back on the list, and into the day's figures, for two minutes.
  const forgetGone = (table, rows, removedIds = []) => {
    const m = ownRows.get(table);
    if (!m) return;
    for (const r of rows) if (r?.deleted_at) m.delete(r.id);
    for (const id of removedIds) m.delete(id);
  };
  const ownFor = (table) => {
    const m = ownRows.get(table);
    if (!m) return [];
    const t = now();
    const out = [];
    for (const [id, v] of m) { if (t - v.at > OWN_ROW_TTL_MS) m.delete(id); else out.push(v.row); }
    return out;
  };

  // ── merging ────────────────────────────────────────────────────────────
  const mergeInto = (key, rows, { removeIds = [], compare } = {}) => {
    const res = mergeRecords(state[key], rows, { tenantId, removeIds, compare });
    return res;
  };

  /** Merge prepared rows into state. Returns the ids that changed. */
  const apply = ({ sales = [], clients = [], invoices = [], salesReturns = [], removed = {} }) => {
    if (disposed) return;
    forgetGone('sales', sales, removed.sales);
    forgetGone('invoices', invoices, removed.invoices);
    const patch = {};
    const s = mergeInto('sales', sales.map(prepSale), { removeIds: removed.sales, compare: byCreatedDesc });
    if (s.changed) patch.sales = s.rows;
    const salesNow = patch.sales || state.sales;
    const c = mergeInto('clients', clients.map(prepClient), { removeIds: removed.clients, compare: byName });
    if (c.changed) patch.clients = c.rows;
    // An invoice's lines are its sale's lines (lib/saleLines.js), so a changed
    // sale re-hydrates its invoice too.
    const changedSaleIds = new Set(s.upserted);
    const relinked = changedSaleIds.size
      ? state.invoices.filter((inv) => changedSaleIds.has(inv?.sale_id) && !invoices.some((x) => x?.id === inv.id))
      : [];
    const invIn = hydrateInvoicesFromSales([...invoices.map(prepInvoice), ...relinked], salesNow);
    const i = mergeInto('invoices', invIn, { removeIds: removed.invoices, compare: byCreatedDescNullsFirst });
    if (i.changed) patch.invoices = i.rows;
    const r = mergeInto('salesReturns', salesReturns, { removeIds: removed.salesReturns, compare: byDateDesc });
    if (r.changed) patch.salesReturns = r.rows;
    // Read from the server meanwhile: that row is the newer one. Gone: forget it.
    for (const [key, rows] of Object.entries({ sales, clients, invoices })) {
      for (const row of rows) {
        const m = made[key].get(row?.id);
        if (m && row.deleted_at) made[key].delete(row.id); else if (m) m.row = row;
      }
      for (const id of removed[key] || []) made[key].delete(id);
    }
    if (Object.keys(patch).length) set(patch);
  };

  /** Write merged server rows through to the local-first cache. */
  const cacheThrough = async (table, raw) => {
    // A store left behind by a shop switch must never write into the cache
    // the next shop is using.
    if (disposed) return;
    const live = raw.filter((x) => x && !x.deleted_at && String(x.tenant_id) === String(tenantId));
    const gone = raw.filter((x) => x && x.deleted_at).map((x) => x.id);
    if (live.length) await cache.put(table, live);
    if (gone.length) await cache.remove(table, gone);
  };

  // ── reads ──────────────────────────────────────────────────────────────
  const fullQueries = {
    // The nested read is ids-in-order first, then the full rows by id with no
    // ORDER BY (lib/fetchIdsThenRows.js): ordering the wide nested rows made
    // Postgres sort ~4 MB and spill to disk on every open. The lean read has
    // no blob and no nesting; ordered whole it sorts in memory, so it stays
    // one query.
    sales: () => (nested
      ? fetchIdsThenRows({
        listIds: () => client.from('sales').select('id')
          .is('deleted_at', null).eq('tenant_id', tenantId)
          .order('created_at', { ascending: false, nullsFirst: false }),
        readRows: (ids) => client.from('sales').select(saleSelect)
          .is('deleted_at', null).eq('tenant_id', tenantId).in('id', ids),
        label: 'sales',
      })
      : fetchAllPages(() => client.from('sales').select(saleSelect)
        .is('deleted_at', null).eq('tenant_id', tenantId)
        .order('created_at', { ascending: false, nullsFirst: false }), { label: 'sales' })),
    // Paged like its siblings. Past 1000 customers the POS could not find
    // the client it was about to put a credit sale on.
    clients: () => fetchAllPages(() => client.from('clients').select('*')
      .is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'clients' }),
    invoices: () => fetchAllPages(() => client.from('invoices').select('*')
      .eq('tenant_id', tenantId).is('deleted_at', null)
      .order('created_at', { ascending: false }), { label: 'invoices' }),
    sales_returns: () => fetchAllPages(() => client.from('sales_returns').select('*')
      .is('deleted_at', null).eq('tenant_id', tenantId)
      .order('date', { ascending: false }), { label: 'sales_returns' }),
  };

  // The Dashboard shows no bill's lines, but on a local-first shop its read is
  // also what keeps them on this device for the Sales page offline. So it asks
  // for every bill's id and version, and downloads only the bills this device
  // does not already have whole. Same rows out, same copy kept.
  const knowsBills = !!(lean && electron && billsHeld);
  if (knowsBills) {
    fullQueries.sales = () => fetchIdsThenRows({
      listIds: () => client.from('sales').select('id, updated_at')
        .is('deleted_at', null).eq('tenant_id', tenantId)
        .order('created_at', { ascending: false, nullsFirst: false }),
      held: billsHeld,
      readRows: (ids) => client.from('sales').select(saleSelect)
        .is('deleted_at', null).eq('tenant_id', tenantId).in('id', ids),
      label: 'sales',
    });
  }

  const throwIf = (res) => { if (res?.error) throw res.error; return res?.data || []; };

  /**
   * The full read. Replaces the lists (a full read is the reconcile: it is the
   * one way a hard delete elsewhere disappears from this screen).
   */
  // Shared read store keys and how each list is patched from the probe. The
  // lean and nested sales reads are different lists.
  const shared = (reuse) => {
    const opt = (key, delta) => ({ key, tenantId, reuse, owner, delta: delta ? { client, keep: (r) => !r.deleted_at, ...delta } : null });
    return {
      sales: opt(nested ? 'sales:nested' : 'sales:lean', { select: saleSelect, compare: byCreatedDesc }),
      clients: opt('clients', { compare: byName }),
      invoices: opt('invoices', { compare: byCreatedDescNullsFirst }),
      sales_returns: opt('sales_returns'),
    };
  };

  /** `opts.reuse`: a screen opening may reuse rows already read (web). */
  const loadAll = (opts) => {
    if (fullInflight) return fullInflight;
    const so = shared(opts?.reuse === true);
    fullInflight = (async () => {
      if (!tenantId) { set({ loading: false }); return; }
      set({ error: null });
      const load = lateCopy.begin();
      const began = madeN;
      // The server's answer, and the rows made since this read began that it leaves out.
      const withMade = (key, show) => (fresh) => show(fresh, madeSince(key, began).filter((o) => !fresh.some((f) => f?.id === o.id)));
      const replaceSales = (fresh, late = []) => {
        marks.sales = advanceWatermark(null, fresh);
        // Server order as it came; re-sorted only when a just-saved row the
        // read missed has to be put back in.
        const own = [...ownFor('sales').filter((o) => !fresh.some((f) => f?.id === o.id) && !late.some((l) => l.id === o.id)), ...late];
        const rows = [...own, ...fresh].map(prepSale);
        const sales = own.length ? rows.sort(byCreatedDesc) : rows;
        // Looking through this device's bills can let the invoices land first;
        // they take their lines from their bill all the same.
        set(knowsBills ? { sales, invoices: hydrateInvoicesFromSales(state.invoices, sales) } : { sales });
      };
      const replaceInvoices = (fresh, late = []) => {
        marks.invoices = advanceWatermark(null, fresh);
        const own = [...ownFor('invoices').filter((o) => !fresh.some((f) => f?.id === o.id) && !late.some((l) => l.id === o.id)), ...late];
        const rows = hydrateInvoicesFromSales([...own, ...fresh].map(prepInvoice), state.sales);
        set({ invoices: own.length ? rows.sort(byCreatedDescNullsFirst) : rows });
      };
      const replaceClients = (fresh) => {
        marks.clients = advanceWatermark(null, fresh);
        set({ clients: fresh.map(prepClient) });
      };
      try {
        const [sales, clients, invoices, returns] = await Promise.all([
          readCacheThenRevalidate('sales', fullQueries.sales, load.server('sales', withMade('sales', replaceSales)), so.sales),
          readCacheThenRevalidate('clients', fullQueries.clients, load.server('clients', replaceClients), so.clients),
          readCacheThenRevalidate('invoices', fullQueries.invoices, load.server('invoices', withMade('invoices', replaceInvoices)), so.invoices),
          readCacheThenRevalidate('sales_returns', fullQueries.sales_returns, load.server('sales_returns', (fresh) => set({ salesReturns: fresh })), so.sales_returns),
        ]);
        if (disposed) return;
        const shown = {
          sales: load.copy('sales', replaceSales)(sales),
          clients: load.copy('clients', replaceClients)(clients),
          invoices: load.copy('invoices', replaceInvoices)(invoices),
        };
        // The server's invoices stay, but may have come before the bills whose
        // lines they show.
        if (!shown.invoices) {
          set({ invoices: hydrateInvoicesFromSales(state.invoices, state.sales) });
        }
        load.copy('sales_returns', (rows) => set({ salesReturns: rows }))(returns);
        for (const key of ['clients', 'sales', 'invoices']) {
          const late = shown[key] ? madeSince(key, began) : [];
          if (late.length) mergeLocal(key, late);
        }
        set({ stale: null });
        lastFullDay = today();
      } catch (err) {
        console.error('useSales Fetch Error:', err);
        set({ error: err?.message || String(err) });
      } finally {
        set({ loading: false });
        fullInflight = null;
      }
    })();
    return fullInflight;
  };

  const readByIds = (table, select, ids) =>
    client.from(table).select(select).eq('tenant_id', tenantId).in('id', ids);

  /**
   * Read back the records a save touched and merge them.
   *
   * Never throws. On failure the save is NOT reported as failed -- it was
   * saved; the list is marked `stale` (with the reason) so the screen can offer
   * a refresh, and the reason is logged.
   *
   * @returns {Promise<{ ok: boolean, error?: Error }>}
   */
  const refreshRecords = async ({
    saleIds = [], invoiceIds = [], invoiceSaleIds = [], clientIds = [], returnIds = [], removedReturnIds = [],
    discoverClients = true,
  } = {}) => {
    if (!tenantId || disposed) return { ok: false };
    const sIds = uniq(saleIds); const iIds = uniq(invoiceIds); const isIds = uniq(invoiceSaleIds);
    let cIds = uniq(clientIds); const rIds = uniq(returnIds);
    const gone = uniq(removedReturnIds);
    recent.mark([...sIds, ...iIds, ...rIds]);
    try {
      const invoiceRead = () => {
        let q = client.from('invoices').select('*').eq('tenant_id', tenantId);
        if (iIds.length && isIds.length) {
          const list = (xs) => xs.map((x) => `"${String(x).replace(/"/g, '\\"')}"`).join(',');
          q = q.or(`id.in.(${list(iIds)}),sale_id.in.(${list(isIds)})`);
        } else if (iIds.length) q = q.in('id', iIds);
        else q = q.in('sale_id', isIds);
        return q;
      };
      const [sRes, iRes, cRes, rRes] = await Promise.all([
        sIds.length ? readByIds('sales', saleSelect, sIds) : null,
        iIds.length || isIds.length ? invoiceRead() : null,
        cIds.length ? readByIds('clients', '*', cIds) : null,
        rIds.length ? readByIds('sales_returns', '*', rIds) : null,
      ]);
      const sales = throwIf(sRes); const invoices = throwIf(iRes);
      let clients = throwIf(cRes); const returns = throwIf(rRes);
      // A client the save moved money for, that the caller could not name
      // (an invoice raised for a client chosen on the server, say).
      const more = !discoverClients ? [] : uniq([...sales.map((x) => x.shopId), ...invoices.map((x) => x.client_id)])
        .filter((id) => !cIds.includes(id));
      if (more.length) {
        clients = clients.concat(throwIf(await readByIds('clients', '*', more)));
        cIds = cIds.concat(more);
      }
      recent.mark(invoices.map((x) => x.id));
      keepOwn('sales', sales); keepOwn('invoices', invoices);
      apply({ sales, invoices, clients, salesReturns: returns, removed: { salesReturns: gone } });
      await Promise.all([
        cacheThrough('sales', sales), cacheThrough('invoices', invoices),
        cacheThrough('clients', clients), cacheThrough('sales_returns', returns),
        gone.length ? cache.remove('sales_returns', gone) : null,
      ]);
      return { ok: true };
    } catch (err) {
      console.error('[useSales] saved, but reading the saved record back failed:', err);
      if (gone.length) apply({ removed: { salesReturns: gone } });
      set({ stale: `Saved. The list may be out of date (${err?.message || err}). Refresh to update it.` });
      return { ok: false, error: err };
    }
  };

  /** Merge a row this tab built itself (shown until the server's copy lands). */
  const patchLocal = (key, rows) => {
    if (electron) for (const row of rows) if (row?.id) made[key]?.set(row.id, { row, n: (madeN += 1) });
    mergeLocal(key, rows);
  };
  const mergeLocal = (key, rows) => {
    if (key === 'invoices') {
      const i = mergeInto('invoices', hydrateInvoicesFromSales(rows.map(prepInvoice), state.sales), { compare: byCreatedDescNullsFirst });
      if (i.changed) set({ invoices: i.rows });
    } else if (key === 'sales') {
      const s = mergeInto('sales', rows.map(prepSale), { compare: byCreatedDesc });
      if (s.changed) set({ sales: s.rows });
    } else if (key === 'clients') {
      const c = mergeInto('clients', rows.map(prepClient), { compare: byName });
      if (c.changed) set({ clients: c.rows });
    }
  };

  // ── realtime ───────────────────────────────────────────────────────────
  const flushRealtime = async (batch) => {
    if (disposed) return;
    const saleIds = (batch.sales || []).filter((id) => !recent.has(id));
    const invoiceIds = (batch.invoices || []).filter((id) => !recent.has(id));
    if (!saleIds.length && !invoiceIds.length) return;
    try {
      const [sRes, iRes] = await Promise.all([
        saleIds.length ? readByIds('sales', saleSelect, saleIds) : null,
        invoiceIds.length ? readByIds('invoices', '*', invoiceIds) : null,
      ]);
      let sales = throwIf(sRes); const invoices = throwIf(iRes);
      // A payment allocated on another till changes the invoice AND its sale's
      // paidAmount/status, but only invoices are subscribed: read the linked
      // sales too (the full refetch this replaces did so by accident).
      const linked = uniq(invoices.map((x) => x.sale_id)).filter((id) => !saleIds.includes(id));
      if (linked.length) sales = sales.concat(throwIf(await readByIds('sales', saleSelect, linked)));
      // Money moved for these clients on the other till: their balances too.
      const cIds = uniq([...sales.map((x) => x.shopId), ...invoices.map((x) => x.client_id)]);
      const clients = cIds.length ? throwIf(await readByIds('clients', '*', cIds)) : [];
      // An id asked for and not returned is gone (hard-deleted, or no longer
      // visible to this shop).
      const missing = (asked, got) => asked.filter((id) => !got.some((r) => r.id === id));
      apply({
        sales, invoices, clients,
        removed: { sales: missing(saleIds, sales), invoices: missing(invoiceIds, invoices) },
      });
      await Promise.all([
        cacheThrough('sales', sales), cacheThrough('invoices', invoices), cacheThrough('clients', clients),
      ]);
    } catch (err) {
      console.error('[useSales] realtime refresh failed; the list may be out of date:', err);
      set({ stale: `Another till's change could not be loaded (${err?.message || err}). Refresh to update the list.` });
    }
  };
  const batcher = createIdBatcher({ delayMs: batchMs, onFlush: flushRealtime, setTimer, clearTimer });

  /** A postgres_changes payload for `sales` or `invoices`. */
  const onRealtime = (table, payload) => {
    if (disposed) return;
    const row = payload?.new && Object.keys(payload.new).length ? payload.new : payload?.old;
    if (!row?.id) return;
    if (row.tenant_id != null && String(row.tenant_id) !== String(tenantId)) return;
    if (payload?.eventType === 'DELETE') {
      apply({ removed: { [table]: [row.id] } });
      cache.remove(table, [row.id]);
      return;
    }
    if (recent.has(row.id)) return;   // this tab's own write, already read back
    batcher.add(table, row.id);
    // The invoice's sale, in the same batch when the payload names it.
    if (table === 'invoices' && row.sale_id) batcher.add('sales', row.sale_id);
  };

  // ── focus ──────────────────────────────────────────────────────────────
  let changedInflight = null;
  const refreshChanged = () => {
    if (!tenantId || disposed) return Promise.resolve();
    if (typeof navigator !== 'undefined' && navigator.onLine === false) return Promise.resolve();
    // First focus of a new day, or nothing to go from: the full read, which
    // is also what picks up rows hard-deleted elsewhere.
    if (lastFullDay !== today() || !marks.sales || !marks.invoices || !marks.clients) return loadAll();
    if (changedInflight) return changedInflight;
    changedInflight = (async () => {
      const since = (k) => sinceWatermark(marks[k], WATERMARK_OVERLAP_MS);
      // Web: one probe call first (shared with every other screen's lists),
      // then read only the lists that moved. A probe error, a restore, or an
      // answer it cannot patch from falls back to the full read.
      let moved = { sales: true, invoices: true, clients: true };
      if (probe && !electron) {
        try {
          const ans = await probe.ask(tenantId, {
            's.sales': { t: 'sales', s: since('sales') },
            's.invoices': { t: 'invoices', s: since('invoices') },
            's.clients': { t: 'clients', s: since('clients') },
          }, client);
          if (disposed) return;
          if (await learnRestore(ans.restored_at)) { changedInflight = null; await loadAll(); return; }
          const ds = { sales: decide(ans.t?.['s.sales'], 'sales'), invoices: decide(ans.t?.['s.invoices'], 'invoices'), clients: decide(ans.t?.['s.clients'], 'clients') };
          if (Object.values(ds).some((d) => d.kind === 'full')) { changedInflight = null; await loadAll(); return; }
          moved = { sales: ds.sales.kind === 'rows', invoices: ds.invoices.kind === 'rows', clients: ds.clients.kind === 'rows' };
        } catch (err) {
          console.warn('[useSales] change check failed; reading the lists whole:', err?.message || err);
          changedInflight = null;
          await loadAll();
          return;
        }
      }
      const none = Promise.resolve({ data: [], error: null });
      const changedQ = (table, select, key) => fetchAllPages(() => client.from(table).select(select)
        .eq('tenant_id', tenantId).gt('updated_at', since(key))
        .order('updated_at', { ascending: true }), { label: `${table} changes` });
      // Same shape as the full read (so the merged list equals a fresh one),
      // and for the same reason read ids first: a busy day's changed rows,
      // nested and ordered, are the same wide sort.
      const changedSales = () => (nested
        ? fetchIdsThenRows({
          listIds: () => client.from('sales').select('id')
            .eq('tenant_id', tenantId).gt('updated_at', since('sales'))
            .order('updated_at', { ascending: true }),
          readRows: (ids) => client.from('sales').select(saleSelect)
            .eq('tenant_id', tenantId).in('id', ids),
          label: 'sales changes',
        })
        : changedQ('sales', saleSelect, 'sales'));
      try {
        const [sRes, iRes, cRes, rRes] = await Promise.all([
          moved.sales ? changedSales() : none,
          moved.invoices ? changedQ('invoices', '*', 'invoices') : none,
          moved.clients ? changedQ('clients', '*', 'clients') : none,
          fullQueries.sales_returns(),
        ]);
        const sales = throwIf(sRes); const invoices = throwIf(iRes);
        const clients = throwIf(cRes); const returns = throwIf(rRes);
        marks.sales = advanceWatermark(marks.sales, sales);
        marks.invoices = advanceWatermark(marks.invoices, invoices);
        marks.clients = advanceWatermark(marks.clients, clients);
        apply({ sales, invoices, clients });
        // Returns: the whole list, because a reversed return is hard-deleted.
        set({ salesReturns: returns.slice().sort(byDateDesc) });
        await Promise.all([
          cacheThrough('sales', sales), cacheThrough('invoices', invoices),
          cacheThrough('clients', clients), returns.length ? cache.put('sales_returns', returns) : null,
        ]);
      } catch (err) {
        console.error('[useSales] refresh on return to the tab failed:', err);
        // No connection: the online badge says so and the next focus retries.
        // Anything else means the list may be behind -- say so.
        if (!isTransportFailure(err)) {
          set({ stale: `Could not check for changes (${err?.message || err}). Refresh to update the list.` });
        }
      } finally {
        changedInflight = null;
      }
    })();
    return changedInflight;
  };

  let disposeTimer = null;
  function dispose() { disposed = true; batcher.cancel(); listeners.clear(); }

  return {
    get state() { return state; },
    /**
     * Listen for changes. When the last listener leaves, the store disposes
     * itself on the next tick -- unless someone subscribes again first, which
     * is what React's StrictMode double-mount does.
     */
    subscribe(fn) {
      if (disposeTimer != null) { clearTimeout(disposeTimer); disposeTimer = null; }
      listeners.add(fn);
      return () => {
        listeners.delete(fn);
        if (!listeners.size && !disposed) {
          disposeTimer = setTimeout(() => { disposeTimer = null; if (!listeners.size) dispose(); }, 0);
        }
      };
    },
    loadAll, refreshRecords, refreshChanged, onRealtime, patchLocal,
    flushRealtime: () => batcher.flush(),
    clearStale: () => set({ stale: null }),
    get watermarks() { return { ...marks }; },
    dispose,
    get disposed() { return disposed; },
  };
}
