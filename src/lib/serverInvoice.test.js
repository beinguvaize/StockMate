import { describe, it, expect, vi } from 'vitest';
import { serverWroteInvoice } from './serverInvoice';

describe('serverWroteInvoice', () => {
  it('walk-in: never, and the server is not asked', async () => {
    const probe = vi.fn(async () => true);
    expect(await serverWroteInvoice({ hasClient: false, owes: true, probe })).toBe(false);
    expect(probe).not.toHaveBeenCalled();
  });

  it('named client with money owed: yes, without asking (as before)', async () => {
    const probe = vi.fn(async () => false);
    expect(await serverWroteInvoice({ hasClient: true, owes: true, probe })).toBe(true);
    expect(probe).not.toHaveBeenCalled();
  });

  it('named client paid in full: what the server says', async () => {
    expect(await serverWroteInvoice({ hasClient: true, owes: false, probe: async () => true })).toBe(true);
    expect(await serverWroteInvoice({ hasClient: true, owes: false, probe: async () => false })).toBe(false);
  });

  it('a queued sale keeps the old rule and is not probed', async () => {
    const probe = vi.fn(async () => true);
    expect(await serverWroteInvoice({ hasClient: true, owes: false, queued: true, probe })).toBe(false);
    expect(probe).not.toHaveBeenCalled();
  });

  it('a failed read counts as written, so no second invoice is made', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await serverWroteInvoice({ hasClient: true, owes: false, probe: async () => { throw new Error('offline'); } })).toBe(true);
    expect(err).toHaveBeenCalled();
    err.mockRestore();
  });
});
