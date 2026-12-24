/**
 * Whole-list reads overlap: which rows may a server answer still change?
 * ==========================================================================
 *
 * A screen counts as loaded once this device's copy is up, and the server
 * answers later. So a second read can start, or a bill be paid and read back,
 * while the first answer is still on its way. It used to replace the whole
 * list, and the copy, whenever it landed: a paid bill went back to unpaid.
 *
 *   1. Reads are numbered as they start. An answer to an older read than the
 *      last one answered for the same list is dropped, for screen and copy.
 *   2. A row read back from the server while a read was out wins over an older
 *      row in that answer, by the server's own updated_at. One the answer does
 *      not have is kept, and one the server said is gone stays gone.
 *
 * Remembered only while a read of that table is out; nothing is written here.
 */
const tables = new Map();       // table -> { out, notes: Map(id -> { n, row }), last: Map(list -> answer) }
let count = 0;

const newer = (a, b) => Date.parse(a?.updated_at) > Date.parse(b?.updated_at);

/** Rows the server gave for a few ids (row null: it says that one is gone). */
export function noteReadBack(table, rows) {
  const t = tables.get(table);
  if (!t) return;
  count += 1;
  for (const { id, row } of rows) t.notes.set(id, { n: count, row });
}

/** A whole-list read is about to be asked. Call `end` when it is over, however it went. */
export function startListRead(table, opts) {
  if (!tables.has(table)) tables.set(table, { out: 0, notes: new Map(), last: new Map() });
  const t = tables.get(table);
  t.out += 1;
  const n = (count += 1);
  const tenantId = opts?.tenantId ?? null;
  const list = `${tenantId}|${opts?.key || table}`;

  /** What was read back since, over the rows of answer number `from`. */
  const withNotes = (rows, from) => {
    if (!t.notes.size) return rows;
    const out = [];
    const has = new Set();
    for (const r of rows) {
      has.add(r?.id);
      const note = t.notes.get(r?.id);
      if (!note) out.push(r);
      else if (!note.row) { if (note.n < from) out.push(r); }
      else out.push(newer(note.row, r) || (note.n > from && !r.updated_at) ? note.row : r);
    }
    for (const [id, note] of t.notes) {
      if (has.has(id) || !note.row || note.n < from) continue;
      if (tenantId == null || String(note.row.tenant_id) !== String(tenantId)) continue;
      const at = opts?.delta?.compare ? out.findIndex((r) => opts.delta.compare(note.row, r) < 0) : 0;
      out.splice(at < 0 ? out.length : at, 0, note.row);
    }
    return out;
  };

  return {
    /**
     * The answer is in. Returns the rows the copy may take from it: none when
     * a later read of this list has answered (`late`), and never one that is
     * older than what the copy was given meanwhile.
     */
    answered(rows, store) {
      if (t.last.get(list)?.n > n) return { late: true, store: [] };
      t.last.set(list, { n, rows, owner: opts?.owner || null });
      // Another list of the same table (a short one, for the Day Book) that was
      // asked later: its columns stay.
      const later = [...t.last.values()].filter((a) => a.n > n);
      const over = new Map(later.flatMap((a) => a.rows.map((r) => [r?.id, r])));
      const kept = store.filter((r) => {
        const note = t.notes.get(r?.id);
        return !note || (note.row ? !(newer(note.row, r) || (note.n > n && !r.updated_at)) : note.n < n);
      });
      return { late: false, store: over.size ? kept.map((r) => (over.has(r?.id) ? { ...r, ...over.get(r.id) } : r)) : kept };
    },
    /** What to show now: the newest answer for this list. Null: this screen has it already. */
    toShow() {
      const last = t.last.get(list);
      if (last.n > n && opts?.owner && last.owner === opts.owner) return null;
      return withNotes(last.rows, last.n);
    },
    end() {
      t.out -= 1;
      if (!t.out) tables.delete(table);
    },
  };
}
