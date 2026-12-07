import { describe, it, expect, vi, beforeEach } from 'vitest';

const enqueueAll = vi.fn(async (ops) => ops.map((_, i) => i + 1));
let prevSeen = 0;

vi.mock('./outbox.js', async (orig) => ({ ...(await orig()), enqueueAll: (...a) => enqueueAll(...a) }));
vi.mock('./authGuard.js', async (orig) => ({ ...(await orig()), touchMaxSeen: vi.fn(async () => prevSeen) }));
vi.mock('./mode.js', async (orig) => ({ ...(await orig()), outboxEnabled: () => true }));
vi.mock('./syncEngine.js', () => ({ syncNow: vi.fn() }));

const { queueMutations } = await import('./hookAdapter.js');
const { isLocalWriteError } = await import('./outbox.js');
const { touchMaxSeen } = await import('./authGuard.js');

const H = 3600000;
const bill = { table: 'process_sale', type: 'rpc', payload: {} };
const expense = { table: 'expenses', type: 'insert', payload: {} };

describe('queueMutations: clock moved back', () => {
  beforeEach(() => { enqueueAll.mockClear(); vi.mocked(touchMaxSeen).mockClear(); });

  it('refuses a bill dated before the latest time seen; nothing queued', async () => {
    prevSeen = Date.now() + 8 * H;
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const e = await queueMutations([bill]).catch((x) => x);
    expect(isLocalWriteError(e)).toBe(true);
    expect(e.reason).toBe('clock-back');
    expect(e.message).toBe("This computer's date and time are earlier than the last time it was used. Fix the date and time, then save the bill again.");
    expect(enqueueAll).not.toHaveBeenCalled();
    err.mockRestore();
  });
  it('a non-bill write still queues (and records the time seen)', async () => {
    prevSeen = Date.now() + 8 * H;
    await expect(queueMutations([expense])).resolves.toEqual([1]);
    expect(touchMaxSeen).toHaveBeenCalled();
  });
  it('inside the slack (time-zone change, small correction) the bill queues', async () => {
    prevSeen = Date.now() + 5 * H;
    await expect(queueMutations([bill])).resolves.toEqual([1]);
    prevSeen = 0;
    await expect(queueMutations([bill])).resolves.toEqual([1]);
  });
});
