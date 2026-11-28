/**
 * Pure helpers for the Bulk add grid and the Excel importer (web redesign).
 * No writes here: both pages keep their own payloads and inserts.
 */

/** GSTIN part-hidden for the screen: it carries the PAN. Never used for a write. */
export function maskGstin(v) {
  const s = String(v ?? '');
  if (s.length <= 5) return s;
  return `${s.slice(0, 2)}${'•'.repeat(s.length - 5)}${s.slice(-3)}`;
}

/** Sentence-case column label without the required star: "Cost Price*" -> "Cost price". */
export function plainLabel(label) {
  const s = String(label || '').replace(/\*$/, '').trim();
  return s.replace(/(\s)([A-Z])([a-z])/g, (m, sp, a, b) => `${sp}${a.toLowerCase()}${b}`)
    .replace(/\bgst\b/gi, 'GST').replace(/\bhsn\b/gi, 'HSN');
}

/**
 * Per-cell checks for one grid row. Same rules the grid always had (required,
 * numeric, the column's own validator); only the words are the mockup's.
 * Returns { [key]: message }.
 */
export function rowErrors(row, cols) {
  const errs = {};
  cols.forEach((c) => {
    const v = String(row[c.key] ?? '').trim();
    const name = plainLabel(c.label);
    if (c.required && !v) errs[c.key] = `${name} is required`;
    else if (c.num && v && isNaN(Number(v))) errs[c.key] = `${name} must be a number`;
    else if (c.validate) {
      const r = c.validate(v);
      if (r !== true && v) errs[c.key] = r;
    }
  });
  return errs;
}

/**
 * Row outcome after a save, from what the server said.
 *   saved   - the insert came back OK
 *   failed  - the server answered no (reason = its own words)
 *   unsure  - the answer never arrived; the row may have saved
 */
export function rowOutcome(error, { firstTryDropped = false, isTransport } = {}) {
  if (!error) return { state: 'saved' };
  const reason = String(typeof error === 'object' && 'message' in error ? (error.message ?? '') : error).trim();
  if (isTransport?.(error)) return { state: 'unsure', reason: reason || 'The connection dropped before the shop answered.' };
  // The chunk's answer was lost, then this row's own id came back as a
  // duplicate: the lost attempt most likely wrote it.
  if (firstTryDropped && (error.code === '23505' || /duplicate key/i.test(reason)) && /pkey/i.test(reason)) {
    return { state: 'unsure', reason: `The first try lost its answer and this row is already in the shop, so it most likely saved (${reason}).` };
  }
  return { state: 'failed', reason: reason || 'The shop refused it and gave no reason.' };
}

/** Counts for the summary tiles. statuses: array of { state, note? }. */
export function summarize(statuses) {
  const s = { sent: 0, saved: 0, noted: 0, failed: 0, unsure: 0 };
  for (const st of statuses) {
    if (!st || st.state === 'skipped' || st.state === 'waiting' || st.state === 'saving') continue;
    s.sent += 1;
    if (st.state === 'saved') { s.saved += 1; if (st.note) s.noted += 1; }
    // 'held' is "not saved because another row was refused": not saved.
    else if (st.state === 'failed' || st.state === 'held') s.failed += 1;
    else if (st.state === 'unsure') s.unsure += 1;
  }
  return s;
}

/** Does this status belong under "Needs a look"? */
export const needsLook = (st) => !!st && (st.state === 'failed' || st.state === 'held' || st.state === 'unsure' || (st.state === 'saved' && !!st.note));

/**
 * Has this row been sent and may it be in the shop? Such a row keeps its id
 * and its content: a saved row is locked, and an unsure row is locked until a
 * re-check says what happened, because whatever it held may already be saved.
 */
export const isLocked = (st) => !!st && (st.state === 'saved' || st.state === 'unsure');

/**
 * bulk_add_products is not on this database (production until the migration
 * ships). PostgREST answers PGRST202 before running anything, so falling back
 * to the old inserts is safe.
 */
export function isMissingRpc(error) {
  if (!error) return false;
  if (error.code === 'PGRST202' || error.code === '42883') return true;
  return /could not find the function/i.test(String(error.message || ''));
}

/**
 * bulk_add_products answer -> per grid row status.
 * sent: [{ r, id }] in the order sent. notes: grid row -> HSN note.
 * The server returns one entry per row sent, matched by id (not position, so
 * a reordered answer cannot put a reason on the wrong row).
 */
export function rpcRowStatuses(data, sent, notes = {}) {
  const byId = new Map((data?.rows || []).map(x => [x.id, x]));
  const out = {};
  for (const { r, id } of sent) {
    const x = byId.get(id);
    if (!x) out[r] = { state: 'unsure', reason: 'The shop did not report this row. Re-check before adding it again.' };
    else if (x.status === 'saved') out[r] = { state: 'saved', note: notes[r] };
    else if (x.status === 'refused') out[r] = { state: 'failed', reason: x.reason || 'The shop refused it and gave no reason.' };
    else out[r] = { state: 'held', reason: x.reason || 'Not saved yet: fix or clear the refused rows, then add again.' };
  }
  return out;
}

/**
 * Re-check after a dropped connection: which of the sent ids are in the shop.
 * found: Set of ids the server has. A row found is saved; a row not found was
 * not written (bulk_add_products is all or nothing, and a single insert either
 * landed or did not), so it goes back to unsent.
 */
export function recheckStatuses(sent, found, notes = {}) {
  const out = {};
  for (const { r, id } of sent) out[r] = found.has(id) ? { state: 'saved', note: notes[r] } : null;
  return out;
}

/**
 * The single "Add item" form through bulk_add_products (one row), so its
 * opening stock goes in through adjust_inventory_atomic (balance row, cost
 * batch, recompute_product_cost) instead of products.stock from the browser.
 *
 * Returns { rpcRow, rest } or null. rpcRow is what bulk_add_products creates
 * the product from; rest is every other column the form saves, written by an
 * update straight after (never stock or costPrice: the database owns both).
 * null = the row is outside bulk_add_products' rules although single create
 * accepts it (no cost price on a service, no selling price on a RAW item, a
 * fractional figure the function would refuse...): the caller keeps the old
 * insert for it, so nothing that saves today stops saving.
 */
export function singleAddSplit(row) {
  if (!row || typeof row !== 'object') return null;
  const name = String(row.name ?? '').trim();
  const sell = Number(row.sellingPrice);
  const cost = Number(row.costPrice);
  const stock = Number(row.stock ?? 0);
  const tax = Number(row.taxRate ?? 0);
  if (!row.id || !name) return null;
  if (!(Number.isFinite(sell) && sell > 0) || !(Number.isFinite(cost) && cost > 0)) return null;
  if (!Number.isFinite(stock) || stock < 0) return null;
  if (!Number.isFinite(tax) || tax < 0 || tax > 100) return null;
  const rpcRow = {
    id: row.id, name, category: row.category ?? null,
    sellingPrice: sell, costPrice: cost, stock, taxRate: tax,
    unit: row.unit ?? null, hsn_code: row.hsn_code ?? null, barcode: row.barcode ?? null,
  };
  const {
    id: _id, tenant_id: _t, created_at: _c, updated_at: _u, stock: _s, costPrice: _cp, ...rest
  } = row;
  return { rpcRow, rest };
}
