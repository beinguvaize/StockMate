import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

/**
 * The browser's Back button and typed addresses, on the website's addresses
 * (/purchases) and on the desktop app's (file://…/index.html#/purchases).
 */
globalThis.React = React;

/** A tab's history: popstate comes after the address has moved, and stops where it is stopped. */
function fakeTab(start) {
  const heard = { popstate: [], beforeunload: [] };
  const at = (href) => {
    const u = new URL(href, start);
    Object.assign(location, { href: u.href, pathname: u.pathname, search: u.search, hash: u.hash });
  };
  const location = { origin: new URL(start).origin, protocol: new URL(start).protocol, host: new URL(start).host, reload() {}, assign() {}, replace() {} };
  const entries = [{ href: new URL(start).href, state: null }];
  let i = 0;
  const pop = () => {
    let stopped = false;
    const e = { type: 'popstate', state: entries[i].state, stopImmediatePropagation() { stopped = true; } };
    for (const f of [...heard.popstate]) { if (stopped) return; f(e); }
  };
  const put = (state, href) => { entries[i] = { state, href: new URL(href ?? location.href, location.href).href }; at(entries[i].href); };
  const history = {
    get state() { return entries[i].state; },
    pushState(state, _t, href) { entries.length = i + 1; i += 1; put(state, href); },
    replaceState(state, _t, href) { put(state, href); },
    go(n) { if (!n || !entries[i + n]) return; i += n; at(entries[i].href); pop(); },
  };
  at(start);
  return {
    location, history,
    listen: (t, f) => heard[t]?.push(f),
    unlisten: (t, f) => { if (heard[t]) heard[t] = heard[t].filter((x) => x !== f); },
    /** The user types another address after the #. */
    typeHash(hash) { entries.length = i + 1; i += 1; put(null, hash); pop(); },
  };
}

const KINDS = [
  ['website', 'BrowserRouter', 'http://localhost/', (p) => p],
  ['desktop app', 'HashRouter', 'file:///Applications/app/dist/index.html', (p) => `#${p}`],
];

describe.each(KINDS)('leaving a half-saved page, %s', (_n, routerName, start, addr) => {
  let dom; let tab; let root; let go; let half;
  const page = () => dom.container.textContent;
  const shownAddress = () => (addr('') === '#' ? tab.location.hash : tab.location.pathname);

  beforeEach(async () => {
    dom = installMiniDom();
    tab = fakeTab(start);
    vi.stubGlobal('location', tab.location);
    vi.stubGlobal('history', tab.history);
    vi.stubGlobal('addEventListener', tab.listen);
    vi.stubGlobal('removeEventListener', tab.unlisten);
    vi.stubGlobal('confirm', vi.fn(() => false));
    dom.document.defaultView = globalThis;
    vi.resetModules();
    const { useLeaveGuard } = await import('./useLeaveGuard');   // before the router, as App.jsx does
    const { createRoot } = await import('react-dom/client');
    const rr = await import('react-router-dom');
    const Router = rr[routerName];
    const Menu = () => { const nav = rr.useNavigate(); React.useEffect(() => { go = nav; }, [nav]); return null; };
    const Purchase = () => { const [open, setOpen] = React.useState(false); React.useEffect(() => { half = setOpen; }, []); useLeaveGuard(open ? 'Leave?' : null, 'x'); return 'the bill'; };
    root = createRoot(dom.container);
    await act(async () => root.render(
      <Router><Menu /><rr.Routes>
        <rr.Route path="/purchases" element={<Purchase />} />
        <rr.Route path="/clients" element="clients" />
        <rr.Route path="*" element="home" />
      </rr.Routes></Router>));
    await act(async () => go('/clients'));
    await act(async () => go('/purchases'));
    await act(async () => half(true));
    expect(page()).toBe('the bill');
  });
  afterEach(async () => { await act(async () => root.unmount()); vi.unstubAllGlobals(); dom.cleanup(); });

  it('Back, and stay: the page and its address stay', async () => {
    await act(async () => tab.history.go(-1));
    expect(confirm).toHaveBeenCalledTimes(1);
    expect([page(), shownAddress()]).toEqual(['the bill', addr('/purchases')]);
  });

  it('two steps back at once, and stay: the same', async () => {
    await act(async () => tab.history.go(-2));
    expect(confirm).toHaveBeenCalledTimes(1);
    expect([page(), shownAddress()]).toEqual(['the bill', addr('/purchases')]);
  });

  it('Back, and leave: the page before is shown', async () => {
    confirm.mockReturnValue(true);
    await act(async () => tab.history.go(-1));
    expect([page(), shownAddress()]).toEqual(['clients', addr('/clients')]);
  });

  it('a menu link, and stay; nothing half-done: no question', async () => {
    await act(async () => go('/clients'));
    expect([page(), shownAddress()]).toEqual(['the bill', addr('/purchases')]);
    await act(async () => half(false));
    confirm.mockClear();
    await act(async () => go('/clients'));
    expect(confirm).not.toHaveBeenCalled();
    expect(page()).toBe('clients');
  });

  it('an address the router did not make, and stay: page and address agree, and Back still asks', async () => {
    await act(async () => tab.typeHash(addr('') === '#' ? '#/clients' : '#top'));
    expect(confirm).toHaveBeenCalledTimes(1);
    expect(page()).toBe('the bill');
    expect(tab.location.hash).toBe(addr('') === '#' ? '#/purchases' : '');
    await act(async () => tab.history.go(-1));
    expect(confirm).toHaveBeenCalledTimes(2);
    expect([page(), shownAddress()]).toEqual(['the bill', addr('/purchases')]);
  });

  it('the page itself was opened by an address the router did not make: one question, and the page stays', async () => {
    await act(async () => half(false));
    if (addr('') === '#') { await act(async () => go('/clients')); await act(async () => tab.typeHash('#/purchases')); } else await act(async () => tab.typeHash('#top'));
    expect([page(), tab.history.state]).toEqual(['the bill', null]);
    await act(async () => half(true));
    await act(async () => tab.history.go(-1));
    expect(confirm).toHaveBeenCalledTimes(1);
    expect(page()).toBe('the bill');
    await act(async () => tab.history.go(-1));
    expect(confirm).toHaveBeenCalledTimes(2);
    expect(page()).toBe('the bill');
  });
});
