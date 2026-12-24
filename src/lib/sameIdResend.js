/**
 * A save that resends the SAME id (after an unclear first try) and is refused
 * with 23505 on that table's own primary key means the first try committed:
 * the row is already there. "Not saved: duplicate key" said the opposite.
 *
 * Never taken on the error's word alone: the row is read back by its id.
 *   'saved'    the row is there: the earlier try saved it
 *   'unknown'  it looked like our row but could not be read back: may be saved
 *   null       not a duplicate of this id: handle the error as before
 */
import { supabase } from './supabase';

export const isOwnKeyDuplicate = (error, table) => {
  if (!error || !table) return false;
  const text = `${error.message || ''} ${error.details || ''}`;
  const dup = String(error.code || '') === '23505' || /duplicate key/i.test(text);
  return dup && text.includes(`${table}_pkey`);
};

export async function sameIdOutcome(error, { table, id, client = supabase } = {}) {
  if (!id || !isOwnKeyDuplicate(error, table)) return null;
  try {
    const { data, error: readErr } = await client.from(table).select('id').eq('id', id).maybeSingle();
    if (readErr) return 'unknown';
    return data ? 'saved' : null;
  } catch {
    return 'unknown';
  }
}
