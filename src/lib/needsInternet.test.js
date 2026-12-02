import { describe, it, expect } from 'vitest';
import {
  readState, unavailable, reasonOf, isTimeout, offlineError, timeoutError, accountsFailedText,
  WORDS, TIMEOUT_REASON, ONLINE_READ_TIMEOUT_MS,
} from './needsInternet';

/**
 * The rule and the words of the "needs internet" state (approved mockup
 * web-redesign/offline-message.html, boards A to E).
 */
describe('which state a read is in', () => {
  it('ok, loading, offline, failed, getting', () => {
    expect(readState({})).toBe('ok');
    expect(readState({ loading: true })).toBe('loading');
    expect(readState({ error: offlineError() })).toBe('offline');
    // The server did not answer, and this computer is offline: offline, not a fault.
    expect(readState({ error: new Error('Failed to fetch'), online: false })).toBe('offline');
    // Online, and the answer did not come: failed (board D).
    expect(readState({ error: timeoutError(), online: true })).toBe('failed');
    expect(readState({ error: { message: 'permission denied for table payroll' } })).toBe('failed');
    // Reading again after a miss: "Getting the latest" (board E, step 2).
    expect(readState({ error: offlineError(), loading: true })).toBe('getting');
  });

  it('only offline and failed hide the figure', () => {
    expect(['ok', 'loading', 'getting', 'offline', 'failed'].map(unavailable)).toEqual([false, false, false, true, true]);
  });
});

describe('the Details line keeps the real reason', () => {
  it('a timeout reads as drawn on board D', () => {
    expect(ONLINE_READ_TIMEOUT_MS).toBe(15000);
    expect(reasonOf(timeoutError())).toBe('no answer after 15 seconds');
    expect(reasonOf(new Error('account_transactions fetch timed out after 15000ms'))).toBe(TIMEOUT_REASON);
    expect(isTimeout(timeoutError())).toBe(true);
  });

  it('any other failure is the server\'s own words, untouched', () => {
    expect(reasonOf({ message: 'permission denied for table account_transactions', code: '42501' }))
      .toBe('permission denied for table account_transactions');
    expect(reasonOf(new TypeError('Failed to fetch'))).toBe('Failed to fetch');
    expect(reasonOf(null)).toBe('');
  });

  it('the failed sentence says "took too long" only when it did', () => {
    expect(accountsFailedText(timeoutError())).toBe('Your internet is on, but bookledger took too long to answer. Nothing was changed. Try again in a moment.');
    expect(accountsFailedText({ message: 'permission denied' })).not.toMatch(/too long/);
    expect(accountsFailedText({ message: 'permission denied' })).toMatch(/^Your internet is on, but bookledger .* Nothing was changed\. Try again in a moment\.$/);
  });
});

describe('the words, exactly as approved', () => {
  it('board A', () => {
    expect(WORDS.accounts.offlineTitle).toBe('Connect to the internet to see your accounts');
    expect(WORDS.accounts.offlineText).toBe('Cash and bank balances and their entries are not kept on this computer. They show here again as soon as you are online.');
    expect(WORDS.wait).toBe('Waiting for internet');
    expect(WORDS.stillWorks).toBe('Sales, stock and bills still work without internet.');
  });
  it('boards B and C', () => {
    expect(WORDS.chip.offline).toBe('Needs internet');
    expect(WORDS.cash.sub).toBe('Connect to see cash and bank');
    expect(WORDS.turnover.sub).toBe('Connect to see how fast stock moves');
    expect(WORDS.pay).toMatchObject({
      lastPay: 'Connect to the internet to see the last payment.',
      stillToPay: 'Connect to the internet to see what is owed.',
      yearSoFar: 'Connect to the internet to see pay for this year.',
      attendance: 'Connect to the internet to see days present.',
    });
  });
  it('boards D and E', () => {
    expect(WORDS.accounts.failedTitle).toBe('Accounts did not load');
    expect(WORDS.chip.failed).toBe('Did not load');
    expect(WORDS.chip.retry).toBe('Try again');
    expect(WORDS.chip.getting).toBe('Getting the latest');
    expect(WORDS.cash.label).toBe('cash balance updated');
  });
  it('no technical words in anything a shopkeeper reads', () => {
    const all = JSON.stringify(WORDS).toLowerCase();
    for (const word of ['sync', 'cache', 'table', 'not saved']) expect(all).not.toContain(word);
  });
});
