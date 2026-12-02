import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * The shared "needs internet" states (approved offline-message boards A to E):
 * each state's words, no figure and no zero inside them, the real reason on
 * the Details line, and Try again only where the internet is on.
 */
vi.mock('../../hooks/useFreshness', () => ({ useReadStatus: () => ({ state: 'ok' }) }));
globalThis.React = React;
const { NeedsInternetPage, NeedsInternetChip, NeedsInternetSub, NeedsInternetBlock } = await import('./NeedsInternet.jsx');
const { WORDS, offlineError, timeoutError } = await import('../../lib/needsInternet');

const text = (el) => renderToStaticMarkup(el).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();
const html = (el) => renderToStaticMarkup(el);
const ACC = { ...WORDS.accounts, failedText: WORDS.accounts.failedTextTimeout };
const noFigure = (t) => { expect(t).not.toMatch(/₹/); expect(t).not.toMatch(/\b0(\.00)?%?\b/); };

/** The first element in a rendered tree whose props match. */
function find(el, pred) {
  if (!el || typeof el !== 'object') return null;
  if (Array.isArray(el)) { for (const c of el) { const f = find(c, pred); if (f) return f; } return null; }
  if (el.props && pred(el)) return el;
  return find(el.props?.children, pred);
}

describe('page state (boards A and D)', () => {
  it('offline: what is missing, a calm waiting line, nothing to press', () => {
    const t = text(<NeedsInternetPage state="offline" words={ACC} error={offlineError()} onRetry={() => {}} />);
    expect(t).toContain('Connect to the internet to see your accounts');
    expect(t).toContain('Cash and bank balances and their entries are not kept on this computer. They show here again as soon as you are online.');
    expect(t).toContain('Waiting for internet');
    expect(t).toContain('Sales, stock and bills still work without internet.');
    expect(t).not.toContain('Try again');
    expect(t).not.toContain('Details');
    noFigure(t);
    // Grey, not red: no failure colour on the offline state.
    expect(html(<NeedsInternetPage state="offline" words={ACC} />)).not.toContain('bad');
  });

  it('failed: says the answer did not come, Try again, and the real reason', () => {
    const t = text(<NeedsInternetPage state="failed" words={ACC} error={timeoutError()} onRetry={() => {}} />);
    expect(t).toContain('Accounts did not load');
    expect(t).toContain('Your internet is on, but bookledger took too long to answer. Nothing was changed. Try again in a moment.');
    expect(t).toContain('Try again');
    expect(t).toContain('Details: no answer after 15 seconds');
    expect(t).not.toContain('Waiting for internet');
    expect(t).not.toMatch(/not saved/i);
    noFigure(t);
  });

  it('failed with a refusal: the server\'s own words', () => {
    const t = text(<NeedsInternetPage state="failed" words={ACC} error={{ message: 'permission denied for table account_transactions' }} />);
    expect(t).toContain('Details: permission denied for table account_transactions');
  });

  it('Try again calls the retry', () => {
    const onRetry = vi.fn();
    const tree = NeedsInternetPage({ state: 'failed', words: ACC, error: timeoutError(), onRetry });
    const button = find(tree, (e) => e.type === 'button');
    button.props.onClick();
    expect(onRetry).toHaveBeenCalledTimes(1);
  });

  it('getting: the latest is being read, a thin line along the top', () => {
    const h = html(<NeedsInternetPage state="getting" words={ACC} error={offlineError()} />);
    expect(text(<NeedsInternetPage state="getting" words={ACC} />)).toContain('Getting the latest');
    expect(h).toContain('upd-bar');
  });
});

describe('one figure (board B) and a card (board C)', () => {
  it('chip: Needs internet offline, Did not load when failed, never a figure', () => {
    expect(text(<NeedsInternetChip state="offline" />)).toBe('Needs internet');
    expect(text(<NeedsInternetChip state="failed" />)).toBe('Did not load');
    expect(text(<NeedsInternetChip state="getting" />)).toBe('Getting the latest');
    expect(html(<NeedsInternetChip state="offline" />)).toContain('bg-well');
  });

  it('the line under a chip: what is missing, or Try again with the reason', () => {
    expect(text(<NeedsInternetSub state="offline" text={WORDS.cash.sub} />)).toBe('Connect to see cash and bank');
    const t = text(<NeedsInternetSub state="failed" text={WORDS.cash.sub} error={timeoutError()} onRetry={() => {}} />);
    expect(t).toContain('Try again');
    expect(t).toContain('Details: no answer after 15 seconds');
    const onRetry = vi.fn();
    const stop = vi.fn();
    const sub = NeedsInternetSub({ state: 'failed', error: timeoutError(), onRetry });
    // Inside a tile that opens the Day Book: Try again does not also open it.
    find(sub, (e) => e.type === 'button').props.onClick({ stopPropagation: stop });
    expect(onRetry).toHaveBeenCalledTimes(1);
    expect(stop).toHaveBeenCalled();
  });

  it('card block: Needs internet and the sentence; failed keeps the reason', () => {
    expect(text(<NeedsInternetBlock state="offline" text={WORDS.pay.lastPay} />))
      .toBe('Needs internet Connect to the internet to see the last payment.');
    const t = text(<NeedsInternetBlock state="failed" text={WORDS.pay.lastPay} error={{ message: 'permission denied' }} onRetry={() => {}} />);
    expect(t).toContain('Did not load');
    expect(t).toContain('Try again');
    expect(t).toContain('Details: permission denied');
  });
});
