import { describe, it, expect, vi } from 'vitest';
import { whenIdle } from './idle';

describe('whenIdle', () => {
  it('uses requestIdleCallback where the browser has it', () => {
    const win = {
      requestIdleCallback: vi.fn(() => 7),
      cancelIdleCallback: vi.fn(),
      setTimeout: vi.fn(),
      clearTimeout: vi.fn(),
    };
    const cb = () => {};
    const cancel = whenIdle(cb, win);
    expect(win.requestIdleCallback).toHaveBeenCalledWith(cb);
    expect(win.setTimeout).not.toHaveBeenCalled();
    cancel();
    expect(win.cancelIdleCallback).toHaveBeenCalledWith(7);
  });

  it('falls back to a timer in Safari, which has no requestIdleCallback', () => {
    const win = { setTimeout: vi.fn(() => 3), clearTimeout: vi.fn() };
    const cb = () => {};
    const cancel = whenIdle(cb, win);
    expect(win.setTimeout).toHaveBeenCalledWith(cb, 200);
    cancel();
    expect(win.clearTimeout).toHaveBeenCalledWith(3);
  });

  it('runs the callback through the fallback timer', () => {
    vi.useFakeTimers();
    const cb = vi.fn();
    whenIdle(cb, { setTimeout, clearTimeout });
    expect(cb).not.toHaveBeenCalled();
    vi.advanceTimersByTime(200);
    expect(cb).toHaveBeenCalledTimes(1);
    vi.useRealTimers();
  });

  it('a cancelled fallback never runs', () => {
    vi.useFakeTimers();
    const cb = vi.fn();
    const cancel = whenIdle(cb, { setTimeout, clearTimeout });
    cancel();
    vi.advanceTimersByTime(1000);
    expect(cb).not.toHaveBeenCalled();
    vi.useRealTimers();
  });
});
