import { vi, beforeAll, afterAll } from 'vitest';

/**
 * For a test file with dated rows: the clock starts at `at` and still moves.
 * Call it at the top of the file, before anything reads the date. It is set
 * again in beforeAll, so the time-travel run (scripts/freeze-clock.js) does
 * not move a file that has chosen its own day.
 */
export function pinClock(at = '2026-12-24T12:00:00+05:30') {
  const pin = () => vi.useFakeTimers({ toFake: ['Date'], shouldAdvanceTime: true, advanceTimeDelta: 1, now: new Date(at) });
  pin();
  beforeAll(pin);
  afterAll(() => { vi.useRealTimers(); });
}
