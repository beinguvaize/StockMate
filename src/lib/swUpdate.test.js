import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createSwUpdater, QUIET_BOOT_MS, SAVE_RETRY_MS, UPDATE_CHECK_MS, MIN_CHECK_GAP_MS } from './swUpdate.js';

class Target {
  constructor() { this.l = {}; }
  addEventListener(t, f) { (this.l[t] ||= new Set()).add(f); }
  removeEventListener(t, f) { this.l[t]?.delete(f); }
  fire(t, ev = {}) { for (const f of [...(this.l[t] || [])]) f({ type: t, ...ev }); }
}

/** A fake navigator.serviceWorker: a controller (a returning visitor) and events. */
const fakeContainer = (controlled = true) => Object.assign(new Target(), { controller: controlled ? {} : null });

describe('reloading onto a new build', () => {
  let t; let win; let doc; let sw; let reload; let busy; let saving;
  const make = (extra = {}) => {
    const u = createSwUpdater({
      container: sw, win, doc, now: () => t, reload,
      isBusy: () => busy, isSaving: () => saving, bootAt: 0, ...extra,
    });
    u.start();
    return u;
  };

  beforeEach(() => {
    vi.useFakeTimers();
    t = 0;
    win = new Target();
    doc = Object.assign(new Target(), { hidden: false });
    sw = fakeContainer();
    reload = vi.fn();
    busy = false;
    saving = false;
  });
  afterEach(() => vi.useRealTimers());

  it('an update during a quiet boot reloads at once', () => {
    make();
    t = 4_000;
    sw.fire('controllerchange');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('after the boot window it waits for the next screen change', () => {
    const u = make();
    t = QUIET_BOOT_MS + 1;
    sw.fire('controllerchange');
    expect(reload).not.toHaveBeenCalled();
    expect(u.pending).toBe(true);
    u.routeChanged();
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('once the user has typed or tapped, no reload until the screen changes', () => {
    const u = make();
    win.fire('pointerdown');
    t = 2_000;
    sw.fire('controllerchange');
    expect(reload).not.toHaveBeenCalled();
    u.routeChanged();
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('an unsaved cart blocks the reload on a screen change; it goes once the cart is gone', () => {
    const u = make();
    busy = true;                       // hasUnsavedWork(): cart with items
    sw.fire('controllerchange');       // quiet boot, but busy: wait
    expect(reload).not.toHaveBeenCalled();
    u.routeChanged();
    expect(reload).not.toHaveBeenCalled();
    busy = false;
    u.routeChanged();
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('typing in a form since the last screen change blocks that change only', () => {
    const u = make();
    const field = { closest: (sel) => (sel.includes('form') ? {} : null) };
    win.fire('input', { target: field });
    sw.fire('controllerchange');
    u.routeChanged();                  // leaving the typed form: wait
    expect(reload).not.toHaveBeenCalled();
    u.routeChanged();                  // the next screen change
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('going to the background reloads, as before', () => {
    const u = make();
    win.fire('keydown');
    sw.fire('controllerchange');
    expect(u.pending).toBe(true);
    doc.hidden = true;
    doc.fire('visibilitychange');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('an update arriving while the tab is hidden reloads at once', () => {
    make();
    win.fire('keydown');
    doc.hidden = true;
    sw.fire('controllerchange');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('never during a save: even the background reload waits for the write to answer', async () => {
    const u = make();
    win.fire('keydown');
    sw.fire('controllerchange');
    saving = true;
    doc.hidden = true;
    doc.fire('visibilitychange');
    expect(reload).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(SAVE_RETRY_MS * 3);
    expect(reload).not.toHaveBeenCalled();
    saving = false;
    await vi.advanceTimersByTimeAsync(SAVE_RETRY_MS);
    expect(reload).toHaveBeenCalledTimes(1);
    expect(u.pending).toBe(true);
  });

  it('a quiet boot with a save in flight does not reload', () => {
    make();
    saving = true;
    sw.fire('controllerchange');
    expect(reload).not.toHaveBeenCalled();
  });

  it('a first visit (no controller before) never reloads', () => {
    sw = fakeContainer(false);
    const u = make();
    sw.fire('controllerchange');
    u.routeChanged();
    doc.hidden = true; doc.fire('visibilitychange');
    expect(reload).not.toHaveBeenCalled();
  });

  it('Electron: nothing is installed at all', () => {
    const u = createSwUpdater({ container: sw, win, doc, now: () => t, reload, isElectron: () => true, bootAt: 0 });
    expect(u.start()).toBe(false);
    expect(sw.l.controllerchange).toBeUndefined();
    expect(win.l.pointerdown).toBeUndefined();
    sw.fire('controllerchange');
    u.routeChanged();
    expect(reload).not.toHaveBeenCalled();
  });

  it('reloads once, however many signals follow', () => {
    const u = make();
    t = QUIET_BOOT_MS + 5;
    sw.fire('controllerchange');
    u.routeChanged(); u.routeChanged();
    doc.hidden = true; doc.fire('visibilitychange');
    sw.fire('controllerchange');
    expect(reload).toHaveBeenCalledTimes(1);
  });
});

describe('the "new version is ready" notice', () => {
  let t; let win; let doc; let sw; let reload; let busy; let saving; let online; let reg;
  const make = (extra = {}) => {
    const u = createSwUpdater({
      container: sw, win, doc, now: () => t, reload,
      isBusy: () => busy, isSaving: () => saving, isOnline: () => online, bootAt: 0, ...extra,
    });
    u.start();
    return u;
  };
  /** The owner's case: on New invoice for hours, typed and clicked, then a deploy. */
  const staleAfterWork = () => {
    const u = make();
    win.fire('pointerdown');
    t = QUIET_BOOT_MS + 60_000;
    sw.fire('controllerchange');
    return u;
  };

  beforeEach(() => {
    vi.useFakeTimers();
    t = 0;
    win = new Target();
    doc = Object.assign(new Target(), { hidden: false });
    reg = { update: vi.fn(() => Promise.resolve()) };
    sw = Object.assign(fakeContainer(), { getRegistration: vi.fn(() => Promise.resolve(reg)) });
    reload = vi.fn();
    busy = false; saving = false; online = true;
  });
  afterEach(() => vi.useRealTimers());

  it('a stale build turns the notice on, and tells whoever listens', () => {
    const u = make();
    const seen = vi.fn();
    u.subscribe(seen);
    expect(u.getState().stale).toBe(false);
    win.fire('pointerdown');
    sw.fire('controllerchange');
    expect(reload).not.toHaveBeenCalled();
    expect(u.getState()).toEqual({ stale: true, dismissed: false });
    expect(seen).toHaveBeenCalledTimes(1);
  });

  it('the screen staying put never reloads by itself; Reload with nothing busy does', () => {
    const u = staleAfterWork();
    vi.advanceTimersByTime(UPDATE_CHECK_MS * 6);
    expect(reload).not.toHaveBeenCalled();
    expect(u.requestReload()).toBe('reloading');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('unsaved work: Reload asks first, and reloads only once the user says so', () => {
    const u = staleAfterWork();
    busy = true;                                   // a cart, an open dialog
    expect(u.requestReload()).toBe('unsaved');
    expect(reload).not.toHaveBeenCalled();
    u.routeChanged();                              // busy: the automatic rule still waits
    expect(reload).not.toHaveBeenCalled();
    expect(u.requestReload({ confirmed: true })).toBe('reloading');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('a half-typed form counts as unsaved work', () => {
    const u = staleAfterWork();
    win.fire('input', { target: { closest: (sel) => (sel.includes('form') ? {} : null) } });
    expect(u.requestReload()).toBe('unsaved');
    expect(reload).not.toHaveBeenCalled();
  });

  it('a save or a sync running: Reload refuses, even when the user confirmed', () => {
    const u = staleAfterWork();
    saving = true;
    expect(u.requestReload()).toBe('saving');
    expect(u.requestReload({ confirmed: true })).toBe('saving');
    expect(reload).not.toHaveBeenCalled();
    saving = false;
    expect(u.requestReload()).toBe('reloading');
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('closing the notice lasts until the next screen change', () => {
    const u = staleAfterWork();
    busy = true;                                   // so the screen change does not reload
    u.dismiss();
    expect(u.getState().dismissed).toBe(true);
    u.routeChanged();
    expect(u.getState()).toEqual({ stale: true, dismissed: false });
    expect(reload).not.toHaveBeenCalled();
  });

  it('a tab opened on a first visit still picks up the NEXT deploy', () => {
    sw = Object.assign(fakeContainer(false), { getRegistration: sw.getRegistration });
    const u = make();
    win.fire('pointerdown');
    sw.fire('controllerchange');                   // the first worker taking over: nothing stale
    expect(u.getState().stale).toBe(false);
    sw.fire('controllerchange');                   // a later deploy
    expect(u.getState().stale).toBe(true);
  });

  it('asks for a new build every 30 minutes, and stops when stopped', async () => {
    const u = make();
    expect(reg.update).not.toHaveBeenCalled();
    t = UPDATE_CHECK_MS;
    await vi.advanceTimersByTimeAsync(UPDATE_CHECK_MS);
    expect(reg.update).toHaveBeenCalledTimes(1);
    t = UPDATE_CHECK_MS * 2;
    await vi.advanceTimersByTimeAsync(UPDATE_CHECK_MS);
    expect(reg.update).toHaveBeenCalledTimes(2);
    u.stop();
    t = UPDATE_CHECK_MS * 5;
    await vi.advanceTimersByTimeAsync(UPDATE_CHECK_MS * 3);
    expect(reg.update).toHaveBeenCalledTimes(2);
    expect(vi.getTimerCount()).toBe(0);
    expect(sw.l.controllerchange.size).toBe(0);
    expect(doc.l.visibilitychange.size).toBe(0);
    expect(win.l.online.size).toBe(0);
  });

  it('coming back into view or online checks too, but never more than once in 5 minutes', async () => {
    make();
    t = 60_000;
    doc.fire('visibilitychange');
    await vi.advanceTimersByTimeAsync(0);
    expect(reg.update).toHaveBeenCalledTimes(1);
    t += 60_000;
    win.fire('online');
    doc.fire('visibilitychange');
    await vi.advanceTimersByTimeAsync(0);
    expect(reg.update).toHaveBeenCalledTimes(1);   // too soon
    t += MIN_CHECK_GAP_MS;
    win.fire('online');
    await vi.advanceTimersByTimeAsync(0);
    expect(reg.update).toHaveBeenCalledTimes(2);
  });

  it('offline, hidden, or already known stale: no request', async () => {
    const u = make();
    t = MIN_CHECK_GAP_MS * 2;
    online = false;
    await u.checkForUpdate();
    doc.hidden = true; doc.fire('visibilitychange');
    await vi.advanceTimersByTimeAsync(0);
    expect(reg.update).not.toHaveBeenCalled();
    online = true; doc.hidden = false;
    win.fire('pointerdown');
    sw.fire('controllerchange');
    t += MIN_CHECK_GAP_MS * 2;
    await u.checkForUpdate();
    expect(reg.update).not.toHaveBeenCalled();
  });

  it('a failed check is quiet and the next one still runs', async () => {
    const u = make();
    reg.update.mockRejectedValueOnce(new Error('Failed to fetch'));
    t = MIN_CHECK_GAP_MS;
    expect(await u.checkForUpdate()).toBe(false);
    t += MIN_CHECK_GAP_MS;
    expect(await u.checkForUpdate()).toBe(true);
    expect(reg.update).toHaveBeenCalledTimes(2);
  });

  it('Electron: no notice, no timer, no checks', async () => {
    const u = make({ isElectron: () => true });
    expect(vi.getTimerCount()).toBe(0);
    sw.fire('controllerchange');
    t = UPDATE_CHECK_MS;
    await u.checkForUpdate();
    expect(u.getState().stale).toBe(false);
    expect(reg.update).not.toHaveBeenCalled();
  });
});

describe('unsaved work flags', async () => {
  const { markUnsaved, hasUnsavedWork, __resetUnsavedWork } = await import('./unsavedWork.js');
  it('each screen clears only its own flag', () => {
    __resetUnsavedWork();
    markUnsaved('pos-cart', true); markUnsaved('pos-checkout', true);
    markUnsaved('pos-checkout', false);
    expect(hasUnsavedWork()).toBe(true);
    markUnsaved('pos-cart', false);
    expect(hasUnsavedWork()).toBe(false);
  });
});
