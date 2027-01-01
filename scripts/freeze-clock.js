// Vitest setup for the time-travel run: start the whole suite's clock at WARP_TO.
//
// A test that only holds *this week* is a deploy blocker with a delay fuse —
// `npm run build` runs the suite through the prebuild hook, so the day it goes
// red is the day Cloudflare stops shipping, silently. See scripts/test-future.sh.
import { vi } from 'vitest';

// Only the date is moved, and it still runs on. With the timers faked too,
// tests of the queue and the local database failed on every date, today's
// included, which says nothing about a date.
// Set once, before the file is loaded: rows and dates made at the top of a test
// file are then of the same day as the tests that read them. Set again later it
// would put the clock back behind them.
if (process.env.WARP_TO) {
  vi.useFakeTimers({ toFake: ['Date'], shouldAdvanceTime: true, advanceTimeDelta: 1, now: new Date(process.env.WARP_TO) });
}
