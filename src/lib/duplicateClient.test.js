import { describe, it, expect, vi } from 'vitest';
import { normName, phoneKey, findDuplicateClients, duplicateWords, safeFindDuplicateClients } from './duplicateClient';

const C = (id, name, phone, extra = {}) => ({ id, name, phone, tenant_id: 't1', outstanding_balance: 0, ...extra });

describe('normName', () => {
  it('lower-cases, trims and collapses runs of spaces', () => {
    expect(normName('  Ramesh   Traders ')).toBe('ramesh traders');
    expect(normName('ramesh  traders')).toBe('ramesh traders');
    expect(normName(null)).toBe('');
  });
});

describe('phoneKey', () => {
  it('keeps the last 10 digits', () => {
    expect(phoneKey('+91 98450 61182')).toBe('9845061182');
    expect(phoneKey('9845061182')).toBe('9845061182');
    expect(phoneKey('098450-61182')).toBe('9845061182');
  });
  it('is null under 10 digits', () => {
    expect(phoneKey('984512')).toBeNull();
    expect(phoneKey('')).toBeNull();
    expect(phoneKey(undefined)).toBeNull();
  });
});

describe('findDuplicateClients', () => {
  const list = [
    C('a', 'Ramesh Traders', '98450 61182'),
    C('b', 'Sri Ganesh Stores', '+91 99001 45276'),
    C('c', 'Kaveri Caterers', '97422 58106'),
  ];

  it('matches a name ignoring capitals and extra spaces', () => {
    const m = findDuplicateClients({ name: 'ramesh  traders', phone: '' }, list);
    expect(m).toEqual([{ client: list[0], sameName: true, samePhone: false }]);
  });

  it('matches a phone on the last 10 digits', () => {
    const m = findDuplicateClients({ name: 'Someone New', phone: '9900145276' }, list);
    expect(m.map((x) => [x.client.id, x.sameName, x.samePhone])).toEqual([['b', false, true]]);
  });

  it('does not compare a phone with fewer than 10 digits', () => {
    expect(findDuplicateClients({ name: 'New', phone: '45276' }, list)).toEqual([]);
    expect(findDuplicateClients({ name: 'New', phone: '61182' }, [C('x', 'Old', '61182')])).toEqual([]);
  });

  it('flags both when name and phone match the same client', () => {
    const m = findDuplicateClients({ name: 'Kaveri Caterers', phone: '+91 97422 58106' }, list);
    expect(m).toEqual([{ client: list[2], sameName: true, samePhone: true }]);
  });

  it('lists several matches, both first, then name, then phone', () => {
    const many = [C('p', 'Other', '9845061182'), C('n', 'ramesh traders', ''), C('both', 'Ramesh Traders', '9845061182')];
    const m = findDuplicateClients({ name: 'Ramesh Traders', phone: '98450 61182' }, many);
    expect(m.map((x) => x.client.id)).toEqual(['both', 'n', 'p']);
  });

  it('skips deleted clients and other shops', () => {
    const l = [C('d', 'Ramesh Traders', '', { deleted_at: '2026-12-01T00:00:00Z' }), C('o', 'Ramesh Traders', '', { tenant_id: 't2' })];
    expect(findDuplicateClients({ name: 'Ramesh Traders' }, l, { tenantId: 't1' })).toEqual([]);
  });

  it('counts a row with no tenant id (a row the screen just added)', () => {
    const l = [{ id: 'q', name: 'Ramesh Traders', phone: '' }];
    expect(findDuplicateClients({ name: 'Ramesh Traders' }, l, { tenantId: 't1' })).toHaveLength(1);
  });

  it('does not list the same client twice', () => {
    const l = [C('a', 'Ramesh Traders', ''), C('a', 'Ramesh Traders', '')];
    expect(findDuplicateClients({ name: 'Ramesh Traders' }, l)).toHaveLength(1);
  });

  it('finds nothing for an empty draft or an empty list', () => {
    expect(findDuplicateClients({ name: '  ', phone: '' }, list)).toEqual([]);
    expect(findDuplicateClients({ name: 'Ramesh Traders' }, null)).toEqual([]);
    expect(findDuplicateClients({ name: 'Ramesh Traders' }, [null, C('z', null, null)])).toEqual([]);
  });
});

describe('duplicateWords', () => {
  const one = (sameName, samePhone) => [{ client: { name: 'Kaveri Caterers' }, sameName, samePhone }];
  it('Web 1: one match on name and phone', () => {
    expect(duplicateWords(one(true, true))).toEqual({
      title: 'Kaveri Caterers is already in your clients',
      sub: 'Same name and phone number as the client you are adding. Open them instead, so all their bills stay in one account.',
      fine: 'Two different people can share a name. Add anyway keeps both.',
    });
  });
  it('one phone-only match talks about a phone', () => {
    const w = duplicateWords(one(false, true));
    expect(w.sub.startsWith('Same phone number as')).toBe(true);
    expect(w.fine).toBe('Two different people can share a phone. Add anyway keeps both.');
  });
  it('at the counter the main action is Use', () => {
    expect(duplicateWords(one(true, false), { action: 'use' }).sub).toContain('Use them on this bill instead');
  });
  it('Phone 2: two matches, one name and one phone', () => {
    const w = duplicateWords([{ client: { name: 'A' }, sameName: true, samePhone: false }, { client: { name: 'B' }, sameName: false, samePhone: true }]);
    expect(w).toEqual({
      title: '2 clients look like this one',
      sub: 'One has the same name, one has the same phone number. Open the right one, or add a new client if neither is them.',
      fine: 'Two different people can share a name or a phone.',
    });
  });
  it('three name matches', () => {
    const m = ['A', 'B', 'C'].map((name) => ({ client: { name }, sameName: true, samePhone: false }));
    expect(duplicateWords(m).sub).toBe('All have the same name. Open the right one, or add a new client if none is them.');
  });
});

describe('safeFindDuplicateClients', () => {
  it('logs a failed check and returns no matches, so the add goes on', () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const bad = { [Symbol.iterator]() { throw new Error('boom'); } };
    expect(safeFindDuplicateClients({ name: 'X' }, bad)).toEqual([]);
    expect(spy).toHaveBeenCalledTimes(1);
    expect(String(spy.mock.calls[0][1])).toContain('boom');
    spy.mockRestore();
  });
});
