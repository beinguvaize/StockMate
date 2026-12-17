import { describe, it, expect } from 'vitest';
import { isOwnKeyDuplicate, sameIdOutcome } from './sameIdResend';

const dup = (t) => ({ code: '23505', message: `duplicate key value violates unique constraint "${t}_pkey"` });
const client = (answer) => ({ from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => answer() }) }) }) });

describe('a same-id resend refused as a duplicate', () => {
  it('only a duplicate of THIS table\'s primary key counts', () => {
    expect(isOwnKeyDuplicate(dup('expenses'), 'expenses')).toBe(true);
    expect(isOwnKeyDuplicate(dup('expense_categories'), 'expenses')).toBe(false);
    expect(isOwnKeyDuplicate({ code: '23505', message: 'duplicate key value violates unique constraint "estimates_number_key"' }, 'estimates')).toBe(false);
    expect(isOwnKeyDuplicate({ code: '23503', message: 'x' }, 'expenses')).toBe(false);
  });

  it('read back: there = saved; read fails = unknown; not there = handle as before', async () => {
    expect(await sameIdOutcome(dup('expenses'), { table: 'expenses', id: 'e1', client: client(() => ({ data: { id: 'e1' }, error: null })) })).toBe('saved');
    expect(await sameIdOutcome(dup('expenses'), { table: 'expenses', id: 'e1', client: client(() => ({ data: null, error: { message: 'x' } })) })).toBe('unknown');
    expect(await sameIdOutcome(dup('expenses'), { table: 'expenses', id: 'e1', client: client(() => { throw new Error('net'); }) })).toBe('unknown');
    expect(await sameIdOutcome(dup('expenses'), { table: 'expenses', id: 'e1', client: client(() => ({ data: null, error: null })) })).toBe(null);
    expect(await sameIdOutcome({ message: 'other' }, { table: 'expenses', id: 'e1', client: client(() => { throw new Error('never'); }) })).toBe(null);
  });
});
