import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The desktop top bar's one sync control (approved "one sync" boards A-D).
 *
 * Static renders pin each state's word and colour and the menu's contents;
 * a miniDom mount pins opening and closing (click, Escape, outside click).
 * miniDom fires no events of its own, so a click is the element's React
 * onClick handler called directly, and document listeners are dispatched.
 */

const state = {};
vi.mock('../context/OfflineContext', () => ({ useOffline: () => state.offline }));
vi.mock('../lib/offline/mode', () => ({
  isDesktopShell: () => !!state.desk,
  showsSyncControl: () => !!state.desk || !!state.localFirst,
}));
vi.mock('../lib/offline/useOfflineGrace', async () => {
  const actual = await vi.importActual('../lib/offline/useOfflineGrace.js');
  return { ...actual, useOfflineGrace: () => state.grace };
});

globalThis.React = React;
const { renderToStaticMarkup } = await import('react-dom/server');
const { MemoryRouter } = await import('react-router-dom');
const { default: SyncControl } = await import('./SyncControl.jsx');

const offline = (over = {}) => ({
  online: true, syncing: false, lastSyncAt: null, pendingCount: 0, failedCount: 0, failedBills: 0,
  syncNow: vi.fn(async () => '2026-12-06T05:00:00Z'), autoSync: true, setAutoSync: vi.fn(),
  autoSyncIntervalMs: 600000, ...over,
});

const render = (props = {}) => renderToStaticMarkup(<MemoryRouter><SyncControl {...props} /></MemoryRouter>);
const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();
const buttonClass = (html) => html.match(/<button[^>]*aria-haspopup="dialog"[^>]*class="([^"]*)"/)?.[1] || '';
const tone = (html) => html.match(/data-tone="([a-z]+)"/)?.[1];
const label = (html) => html.match(/data-testid="sync-control-label">([^<]*)</)?.[1];

beforeEach(() => {
  state.desk = true;
  state.localFirst = false;
  state.grace = null;
  state.offline = offline();
});

describe('SyncControl: where it shows', () => {
  it('renders nothing in an ordinary browser (WebSyncControl shows there)', () => {
    state.desk = false;
    expect(render()).toBe('');
  });
  it('a web shop with local-first saving switched on gets the full desktop control and menu', () => {
    state.desk = false; state.localFirst = true;
    const html = render({ defaultOpen: true });
    expect(label(html)).toBe('Synced');
    expect(text(html)).toContain('Waiting to send 0');
    expect(text(html)).toContain('Sync Diagnostics');
  });
  it('renders one button on the desktop shell, menu closed', () => {
    const html = render();
    expect(html).toContain('aria-haspopup="dialog"');
    expect(html).toContain('aria-expanded="false"');
    expect(html).not.toContain('data-testid="sync-menu"');
    expect(html).toContain('role="status"');
    expect(text(html)).toContain('Sync: Synced');
  });
});

describe('SyncControl: word and colour per state', () => {
  it('Synced: quiet, fill and chevron only on hover / focus / open', () => {
    const html = render();
    expect(label(html)).toBe('Synced');
    expect(tone(html)).toBe('quiet');
    const cls = buttonClass(html);
    expect(cls).toContain('hover:bg-tile');
    expect(cls).toContain('focus-visible:bg-tile');
    expect(cls).toContain('aria-expanded:bg-tile');
    expect(cls.split(/\s+/).filter((c) => c.startsWith('bg-'))).toEqual([]);   // no resting fill
    expect(html).toContain('opacity-0 group-hover:opacity-70');
    expect(html).toContain('bg-good');
  });
  it('Syncing: amber, with the turning ring', () => {
    state.offline = offline({ syncing: true });
    const html = render();
    expect(label(html)).toBe('Syncing');
    expect(buttonClass(html)).toContain('bg-amber-soft text-amber-text');
    expect(html).toContain('upd-ring');
  });
  it('N to send: amber, counting only what is waiting', () => {
    state.offline = offline({ pendingCount: 3 });
    const html = render();
    expect(label(html)).toBe('3 to send');
    expect(buttonClass(html)).toContain('bg-amber-soft');
    expect(html).toContain('rounded-pill bg-amber"');
  });
  it('a bill queued a moment ago: still Synced; the menu counts it', () => {
    state.offline = offline({ pendingCount: 2, sendingSoonCount: 2 });
    const html = render({ defaultOpen: true });
    expect([label(html), tone(html)]).toEqual(['Synced', 'quiet']);
    expect(text(html)).toContain('Waiting to send 2');
    state.offline = offline({ pendingCount: 3, sendingSoonCount: 2 });
    expect(label(render())).toBe('3 to send');
  });
  it('Offline: grey', () => {
    state.offline = offline({ online: false });
    const html = render();
    expect(label(html)).toBe('Offline');
    expect(buttonClass(html)).toContain('bg-well text-ink-2');
    expect(html).toContain('bg-faint');
  });
  it('Offline far from the deadline stays grey but says the days; near it, amber', () => {
    state.offline = offline({ online: false });
    state.grace = { daysLeft: 20, pendingCount: 0 };
    const far = render();
    expect(label(far)).toBe('Offline, 20 days left');
    expect(buttonClass(far)).toContain('bg-well text-ink-2');
    state.grace = { daysLeft: 3, pendingCount: 0 };
    const html = render();
    expect(label(html)).toBe('Offline, 3 days left');
    expect(buttonClass(html)).toContain('bg-amber-soft');
  });
  it('Not sent: red, and it wins', () => {
    state.offline = offline({ online: false, syncing: true, pendingCount: 5, failedCount: 2, failedBills: 2 });
    const html = render();
    expect(label(html)).toBe('2 bills not sent');
    expect(buttonClass(html)).toContain('bg-bad-soft text-bad-text');
    expect(html).toContain('rounded-pill bg-bad"');
  });
});

describe('SyncControl: the menu', () => {
  it('synced: status, last synced, waiting 0, auto-sync, Sync now then Diagnostics', () => {
    state.offline = offline({ lastSyncAt: new Date(Date.now() - 120000).toISOString() });
    const html = render({ defaultOpen: true });
    const t = text(html);
    expect(html).toContain('aria-expanded="true"');
    expect(html).toContain('role="dialog"');
    expect(t).toContain('Synced Online');
    expect(t).toMatch(/Last synced \d{1,2}:\d{2} (am|pm) · 2 min ago/);
    expect(t).toContain('Waiting to send 0');
    expect(t).toContain('Auto-sync Every 10 minutes');
    expect(html).toContain('role="switch" aria-checked="true"');
    expect(t.indexOf('Sync now')).toBeLessThan(t.indexOf('Sync Diagnostics'));
    expect(html).not.toContain('data-testid="sync-refused"');
  });
  it('waiting to send leaves out the refused; refused are shown apart as not sent', () => {
    state.offline = offline({ pendingCount: 5, failedCount: 2, failedBills: 2 });
    const html = render({ defaultOpen: true });
    const t = text(html);
    expect(html).toMatch(/data-testid="sync-waiting">3</);
    expect(t).toContain('2 bills not sent');
    expect(t).toContain('The server refused them.');
    expect(t).toContain('They stay on this computer and are tried again with every sync. Do not enter them a second time.');
    // Diagnostics first (red), Sync now second.
    expect(t.indexOf('Open Sync Diagnostics')).toBeLessThan(t.indexOf('Sync now'));
  });
  it('never synced says so; offline disables Sync now', () => {
    state.offline = offline({ online: false });
    const html = render({ defaultOpen: true });
    expect(text(html)).toContain('Last synced Not yet');
    expect(html).toMatch(/<button[^>]*disabled=""[^>]*data-testid="sync-now"/);
  });
});

// ── open / close, mounted ────────────────────────────────────────────────
describe('SyncControl: open and close', () => {
  let dom; let root; let act;
  const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
  const find = (pred) => walk(dom.container, pred)[0];
  const byTestId = (id) => find((n) => n.getAttribute?.('data-testid') === id);
  const trigger = () => find((n) => n.getAttribute?.('aria-haspopup') === 'dialog');
  const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
  const click = async (el) => act(async () => { props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
  const docEvent = async (ev) => act(async () => { document.dispatchEvent(ev); });

  beforeEach(async () => {
    dom = installMiniDom();
    ({ act } = await import('react'));
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
    await act(async () => { root.render(<MemoryRouter><SyncControl /></MemoryRouter>); });
  });
  afterEach(async () => {
    await act(async () => root.unmount());
    dom.cleanup();
  });

  it('click opens it, click again closes it', async () => {
    expect(byTestId('sync-menu')).toBeUndefined();
    await click(trigger());
    expect(trigger().getAttribute('aria-expanded')).toBe('true');
    expect(byTestId('sync-menu')).toBeDefined();
    await click(trigger());
    expect(trigger().getAttribute('aria-expanded')).toBe('false');
    expect(byTestId('sync-menu')).toBeUndefined();
  });

  it('Escape closes it and gives focus back to the control', async () => {
    await click(trigger());
    await docEvent({ type: 'keydown', key: 'Enter' });
    expect(byTestId('sync-menu')).toBeDefined();
    await docEvent({ type: 'keydown', key: 'Escape' });
    expect(byTestId('sync-menu')).toBeUndefined();
    expect(document.activeElement).toBe(trigger());
  });

  it('a click outside closes it; a click inside does not', async () => {
    await click(trigger());
    await docEvent({ type: 'mousedown', target: byTestId('sync-waiting') });
    expect(byTestId('sync-menu')).toBeDefined();
    await docEvent({ type: 'mousedown', target: document.body });
    expect(byTestId('sync-menu')).toBeUndefined();
  });

  it('Sync now runs the sync and closes the menu', async () => {
    await click(trigger());
    await click(byTestId('sync-now'));
    expect(state.offline.syncNow).toHaveBeenCalledTimes(1);
    expect(byTestId('sync-menu')).toBeUndefined();
  });

  it('the auto-sync switch flips the saved choice', async () => {
    await click(trigger());
    await click(find((n) => n.getAttribute?.('role') === 'switch'));
    expect(state.offline.setAutoSync).toHaveBeenCalledWith(false);
  });
});
