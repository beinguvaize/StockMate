import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createSwUpdater, QUIET_BOOT_MS, SAVE_RETRY_MS } from './swUpdate.js';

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
