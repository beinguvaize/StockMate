import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The web top bar's one status control, in a browser (approved websync boards
 * 01-04). Static renders pin each state's words and colour and the menu's
 * rows; a miniDom mount pins opening, closing, Refresh now and its failure.
 * miniDom fires no events of its own, so a click is the element's React
 * onClick called directly, and document listeners are dispatched.
 */

const state = {};
vi.mock('../context/OfflineContext', () => ({ useOffline: () => state.offline }));
vi.mock('../hooks/useFreshness', () => ({ useReadStatus: () => state.status }));
vi.mock('../hooks/useNeedsInternet', () => ({ useRefillNote: () => state.refill }));
vi.mock('../lib/refreshNow', () => ({
  refreshNow: (...a) => state.refreshNow(...a),
  // "Last updated" over every read on the page (store lists and readers).
  pageReads: { readAt: () => state.status.readAt, subscribe: () => () => {}, version: 0 },
}));

globalThis.React = React;
const { renderToStaticMarkup } = await import('react-dom/server');
const { default: WebSyncControl } = await import('./WebSyncControl.jsx');

const NOW = Date.now();
const MIN = 60_000;
const status = (over = {}) => ({ state: 'ok', savedAt: null, error: null, change: null, readAt: NOW - 2 * MIN, retry: () => {}, ...over });

const render = (props = {}) => renderToStaticMarkup(<WebSyncControl {...props} />);
const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();
const buttonClass = (html) => html.match(/<button[^>]*aria-haspopup="dialog"[^>]*class="([^"]*)"/)?.[1] || '';
const tone = (html) => html.match(/data-tone="([a-z]+)"/)?.[1];
const label = (html) => html.match(/data-testid="web-sync-label">([^<]*)</)?.[1];

beforeEach(() => {
  state.offline = { online: true };
  state.status = status();
  state.refill = null;
  state.refreshNow = vi.fn(async () => ({ ok: true, error: null }));
});

describe('WebSyncControl: one real button', () => {
  it('a button with a menu, closed, with live status text', () => {
    const html = render();
    expect(html).toContain('<button');
    expect(html).toContain('aria-haspopup="dialog"');
    expect(html).toContain('aria-expanded="false"');
    expect(html).not.toContain('data-testid="web-sync-menu"');
    expect(html).toMatch(/role="status"[^>]*>Up to date</);
  });
  it('no round refresh button beside it', () => {
    const html = render();
    expect(html.match(/<button/g)).toHaveLength(1);
    expect(html).not.toContain('Sync now');
  });
});

describe('WebSyncControl: word and colour per state (board 02)', () => {
  it('Up to date: quiet, no fill, arrow only on hover / focus / open', () => {
    const html = render();
    expect(label(html)).toBe('Up to date');
    expect(tone(html)).toBe('calm');
    const cls = buttonClass(html);
    expect(cls).toContain('hover:bg-tile');
    expect(cls).toContain('focus-visible:bg-tile');
    expect(cls.split(/\s+/).filter((c) => c.startsWith('bg-'))).toEqual([]);
    expect(html).toContain('opacity-0 group-hover:opacity-70');
    expect(html).toContain('bg-good');
    expect(html).toMatch(/title="Last updated \d{1,2}:\d{2} (am|pm)"/);
  });
  it('Updating: grey fill, turning ring, the saved copy time', () => {
    state.status = status({ state: 'updating', savedAt: new Date(2026, 11, 6, 10, 12).getTime() });
    const html = render();
    expect(label(html)).toBe('Updating');
    expect(buttonClass(html)).toContain('bg-tile text-body');
    expect(html).toContain('upd-ring');
    expect(text(html)).toContain('Updating saved 10:12 am');
  });
  it('Up to date with new rows: green fill and the phrase', () => {
    state.status = status({ change: { key: 'sales', table: 'sales', count: 2, at: Date.now() } });
    const html = render();
    expect(label(html)).toBe('Up to date · 2 new sales');
    expect(buttonClass(html)).toContain('bg-good-soft text-good-text');
  });
  it('the refill note keeps its behaviour: "Up to date · cash balance updated", green', () => {
    state.refill = { text: 'cash balance updated', at: Date.now() };
    const html = render();
    expect(label(html)).toBe('Up to date · cash balance updated');
    expect(tone(html)).toBe('news');
  });
  it('Not up to date: amber, saved copy time, no "Try again" in the pill', () => {
    state.status = status({ state: 'stale', error: 'Failed to fetch', savedAt: new Date(2026, 11, 6, 10, 12).getTime() });
    const html = render();
    expect(label(html)).toBe('Not up to date');
    expect(buttonClass(html)).toContain('bg-amber-soft text-amber-text');
    expect(html).toContain('bg-amber"');
    expect(text(html)).toContain('saved 10:12 am');
    expect(text(html)).not.toContain('Try again');
  });
  it('Offline: grey, and it wins over everything', () => {
    state.offline = { online: false };
    state.status = status({ state: 'stale', error: 'x' });
    const html = render();
    expect(label(html)).toBe('Offline');
    expect(buttonClass(html)).toContain('bg-well text-ink-2');
    expect(html).toContain('bg-faint');
    expect(text(html)).not.toMatch(/days? left/);
  });
});

describe('WebSyncControl: the menu (boards 03, 04)', () => {
  it('up to date: state, Online, last updated, the note, Refresh now; nothing desktop-only', () => {
    const html = render({ defaultOpen: true });
    const t = text(html);
    expect(html).toContain('aria-expanded="true"');
    expect(html).toContain('role="dialog"');
    expect(t).toContain('Up to date Online');
    expect(t).toMatch(/Last updated \d{1,2}:\d{2} (am|pm) · 2 min ago/);
    expect(t).toContain('Gets the latest by itself when you come back to this tab and after you save.');
    expect(html).toMatch(/data-testid="web-refresh-now"[^>]*>.*Refresh now/);
    for (const gone of ['Auto-sync', 'Waiting to send', 'Sync Diagnostics', 'not sent', 'days left', 'Sync now']) {
      expect(t).not.toContain(gone);
    }
  });
  it('last updated unknown: the row is left out, never guessed', () => {
    state.status = status({ readAt: null });
    const html = render({ defaultOpen: true });
    expect(text(html)).not.toContain('Last updated');
    expect(html).not.toContain('title="Last updated');
  });
  it('not up to date: the server\'s reason, the saved copy, and Try again', () => {
    const savedAt = NOW - 34 * MIN;
    state.status = status({ state: 'stale', error: 'Failed to fetch', savedAt, readAt: savedAt });
    const html = render({ defaultOpen: true });
    const t = text(html);
    expect(t).toContain('Not up to date Online');
    expect(t).toContain('Could not get the latest from the server.');
    expect(t).toMatch(/copy saved on this computer at \d{1,2}:\d{2} (am|pm)\. Payments and stock changes wait until it is confirmed\./);
    expect(t).toContain('Reason: Failed to fetch');
    expect(t).toMatch(/Last updated \d{1,2}:\d{2} (am|pm) · 34 min ago/);
    expect(t).toContain('Try again');
    expect(t).not.toContain('Refresh now');
    expect(t).not.toContain('Gets the latest by itself');
  });
  it('offline: says plainly nothing can be saved; Refresh now needs internet and is off', () => {
    state.offline = { online: false };
    const html = render({ defaultOpen: true });
    const t = text(html);
    expect(t).toContain('Offline No internet');
    expect(t).toContain('Nothing can be saved until the internet is back.');
    expect(t).toContain('The browser keeps no bills to send later.');
    expect(t).toContain('Refresh now · needs internet');
    expect(html).toMatch(/<button[^>]*disabled=""[^>]*data-testid="web-refresh-now"/);
    expect(t).not.toMatch(/days? left/);
  });
});

// ── mounted: open / close, Refresh now ───────────────────────────────────
describe('WebSyncControl: open, close and Refresh now', () => {
  let dom; let root; let act;
  const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
  const find = (pred) => walk(dom.container, pred)[0];
  const byTestId = (id) => find((n) => n.getAttribute?.('data-testid') === id);
  const trigger = () => find((n) => n.getAttribute?.('aria-haspopup') === 'dialog');
  const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
  const click = async (el) => act(async () => { await props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
  const docEvent = async (ev) => act(async () => { document.dispatchEvent(ev); });
  const rawText = (n) => (n.nodeType === 3 ? n.nodeValue : (n.childNodes || []).map(rawText).join(''));
  const textOf = (n) => rawText(n).replace(/\s+/g, ' ').trim();
  // StrictMode, as the app runs it: mount, unmount, mount again.
  const mount = async () => { await act(async () => { root.render(<React.StrictMode><WebSyncControl /></React.StrictMode>); }); };

  beforeEach(async () => {
    dom = installMiniDom();
    ({ act } = await import('react'));
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
  });
  afterEach(async () => {
    await act(async () => root.unmount());
    dom.cleanup();
  });

  it('click opens it, click again closes it', async () => {
    await mount();
    expect(byTestId('web-sync-menu')).toBeUndefined();
    await click(trigger());
    expect(trigger().getAttribute('aria-expanded')).toBe('true');
    expect(byTestId('web-sync-menu')).toBeDefined();
    await click(trigger());
    expect(trigger().getAttribute('aria-expanded')).toBe('false');
    expect(byTestId('web-sync-menu')).toBeUndefined();
  });

  it('Escape closes it and gives focus back to the control', async () => {
    await mount();
    await click(trigger());
    await docEvent({ type: 'keydown', key: 'Enter' });
    expect(byTestId('web-sync-menu')).toBeDefined();
    await docEvent({ type: 'keydown', key: 'Escape' });
    expect(byTestId('web-sync-menu')).toBeUndefined();
    expect(document.activeElement).toBe(trigger());
  });

  it('a click outside closes it; a click inside does not', async () => {
    await mount();
    await click(trigger());
    await docEvent({ type: 'mousedown', target: byTestId('web-sync-last') });
    expect(byTestId('web-sync-menu')).toBeDefined();
    await docEvent({ type: 'mousedown', target: document.body });
    expect(byTestId('web-sync-menu')).toBeUndefined();
  });

  it('Refresh now runs the page re-read once; the control says Updating meanwhile', async () => {
    let finish;
    state.refreshNow = vi.fn(() => new Promise((r) => { finish = r; }));
    await mount();
    await click(trigger());
    await act(async () => { props(byTestId('web-refresh-now')).onClick(); });
    expect(state.refreshNow).toHaveBeenCalledTimes(1);
    expect(textOf(byTestId('web-sync-label'))).toBe('Updating');
    expect(textOf(byTestId('web-refresh-now'))).toContain('Refreshing');
    await act(async () => { finish({ ok: true, error: null }); });
    expect(textOf(byTestId('web-sync-label'))).toBe('Up to date');
    expect(byTestId('web-sync-menu')).toBeDefined();   // the result shows in place
  });

  it('a failed refresh turns the control Not up to date and the menu shows the server\'s reason', async () => {
    state.refreshNow = vi.fn(async () => ({ ok: false, error: 'JWT expired' }));
    await mount();
    await click(trigger());
    await click(byTestId('web-refresh-now'));
    expect(textOf(byTestId('web-sync-label'))).toBe('Not up to date');
    expect(textOf(byTestId('web-sync-reason'))).toContain('Reason: JWT expired');
    expect(textOf(byTestId('web-refresh-now'))).toContain('Try again');
    // Try again: a new attempt, and success clears the problem state.
    state.refreshNow = vi.fn(async () => ({ ok: true, error: null }));
    await click(byTestId('web-refresh-now'));
    expect(state.refreshNow).toHaveBeenCalledTimes(1);
    expect(textOf(byTestId('web-sync-label'))).toBe('Up to date');
    expect(byTestId('web-sync-reason')).toBeUndefined();
  });

  it('offline: Refresh now does nothing', async () => {
    state.offline = { online: false };
    await mount();
    await click(trigger());
    await click(byTestId('web-refresh-now'));
    expect(state.refreshNow).not.toHaveBeenCalled();
  });
});
