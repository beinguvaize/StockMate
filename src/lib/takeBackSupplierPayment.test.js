import 'fake-indexeddb/auto';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

/** Taking a refused supplier payment out of the queue: the real queue, notes and lock rule; only the server is a stand-in. */
const S = vi.hoisted(() => ({ syncing: false }));
vi.mock('./offline/mode.js', async (o) => ({ ...(await o()), isElectron: () => true, localFirstEnabled: () => true, outboxEnabled: () => true }));
vi.mock('./supabase', () => ({ supabase: {}, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('./offline/syncEngine', async (o) => ({ ...(await o()), getSyncing: () => S.syncing }));
const outbox = await import('./offline/outbox');
const { changeNote, forgetNote, noteOf, readNotes, writeNote } = await import('./supplierPaymentJournal');
const { takeBackSupplierPayment } = await import('./takeBackSupplierPayment');

const add = async (id, refused, table = 'settle_supplier_payment') => {
  const payload = { p_id: id, p_tenant_id: 't1', p_supplier_id: 's1', p_amount: 500, p_method: 'CASH', p_date: '2026-12-29', ...(table === 'settle_purchase_payment' ? { p_purchase_id: 'B1' } : {}) };
  await writeNote(noteOf(table, payload, { queued: true }));
  const opId = await outbox.enqueue({ table, type: 'rpc', payload });
  if (refused) { await outbox.bumpAttempts(opId, { lastError: 'Bill is locked', lastCode: 'DB-04' }); await asked(id); }
  return opId;
};
const opOf = async (id) => (await outbox.allOps()).find((o) => o.payload.p_id === id);
/** The server was asked after the last try, and does not have it. */
const asked = async (id) => changeNote(id, { checked: { is: 'absent', of: (await opOf(id)).lastAttemptAt } });
const left = async () => (await outbox.allOps()).map((o) => o.payload.p_id);
const dropped = async () => (await readNotes('t1')).filter((n) => n.dropped).map((n) => n.id);
const absent = vi.fn(async () => 'absent');
const take = (id = 'NO') => takeBackSupplierPayment('t1', id, absent);
let locks;   // held: the lock is ours now. busy: another tab has it

beforeEach(async () => {
  S.syncing = false; absent.mockClear();
  locks = { held: false, busy: false, names: [], request: async (name, _how, fn) => { locks.names.push(name); if (locks.busy) return fn(null); locks.held = true; try { return await fn({ name }); } finally { locks.held = false; } } };
  Object.defineProperty(globalThis.navigator, 'locks', { value: locks, configurable: true });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  outbox.setActiveOwner('t1'); await outbox.clearOps();
  for (const n of await readNotes('t1')) await forgetNote(n.id);
});
afterEach(() => { delete globalThis.navigator.locks; outbox.setActiveOwner(null); vi.restoreAllMocks(); });

describe('taking a refused supplier payment out of the queue', () => {
  it('only that one goes: the other supplier payments, refused or waiting, and everything else stay', async () => {
    await add('FIRST'); await add('OTHER-NO', true); await add('NO', true, 'settle_purchase_payment'); await add('LINE', false, 'settle_purchase_payment');
    await outbox.enqueue({ table: 'expenses', type: 'insert', payload: { id: 'E1' } });
    expect(await take()).toEqual({ ok: true });
    expect(await left()).toEqual(['FIRST', 'OTHER-NO', 'LINE', undefined]); expect(await dropped()).toEqual(['NO']);
  });

  it('under the lock of the sync: asked and removed while it is held', async () => {
    await add('NO', true);
    const real = IDBObjectStore.prototype.delete; const when = [];
    vi.spyOn(IDBObjectStore.prototype, 'delete').mockImplementation(function del(k) { if (this.name === 'outbox') when.push(['removed', locks.held]); return real.call(this, k); });
    absent.mockImplementationOnce(async () => { when.push(['asked', locks.held]); return 'absent'; });
    expect(await take()).toEqual({ ok: true });
    expect(when).toEqual([['asked', true], ['removed', true]]); expect(locks.names).toEqual(['stockmate-sync']);
  });

  it.each([['another tab is sending', () => { locks.busy = true; }], ['this tab is sending', () => { S.syncing = true; }]])('%s: nothing is touched', async (_w, busy) => {
    await add('NO', true); busy();
    expect(await take()).toMatchObject({ ok: false, why: expect.stringMatching(/syncing now/) });
    expect(await left()).toEqual(['NO']); expect(await dropped()).toEqual([]);
  });

  it.each([
    ['tried again without an answer', async (opId) => outbox.bumpAttempts(opId, { lastError: 'Failed to fetch' })],
    ['refused again, and not asked about since', async (opId) => { await new Promise((r) => { setTimeout(r, 5); }); await outbox.bumpAttempts(opId, { lastError: 'Bill is locked' }); }],
    ['set to be sent again (Retry All)', async (opId) => { await outbox.bumpAttempts(opId, { status: 'FAILED' }); await outbox.resetFailed(); }],
  ])('not refused any more, %s: it stays, although the server does not have it', async (_w, change) => {
    const opId = await add('NO', true); await change(opId);
    expect(await take()).toMatchObject({ ok: false, why: expect.stringMatching(/not refused any more/) });
    expect(await left()).toEqual(['NO']); expect(await dropped()).toEqual([]);
  });

  it('the device does not remove it: that is said, and it is not taken for gone', async () => {
    await add('NO', true);
    const real = IDBObjectStore.prototype.delete;
    vi.spyOn(IDBObjectStore.prototype, 'delete').mockImplementation(function del(k) { if (this.name === 'outbox') throw new Error('disk'); return real.call(this, k); });
    expect(await take()).toMatchObject({ ok: false, why: expect.stringMatching(/could not take it out of the queue/) });
    expect(await left()).toEqual(['NO']); expect(await dropped()).toEqual([]);
  });

  it.each([['there', /has this payment/], [null, /could not be asked/]])('the server says %s: it stays', async (is, why) => {
    await add('NO', true); absent.mockImplementationOnce(async () => is);
    expect(await take()).toMatchObject({ ok: false, why: expect.stringMatching(why) }); expect(await left()).toEqual(['NO']);
  });
});
