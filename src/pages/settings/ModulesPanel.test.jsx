import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';

/**
 * Kind of business in Settings. The real TenantProvider and the real panels;
 * only the server is a stand-in, which answers as 20270312 does.
 */
const srv = vi.hoisted(() => ({ tenant: null, calls: [], next: null, written: [], read: null, fresh: 0 }));
vi.mock('../../lib/supabase', () => {
  const row = () => ({ data: srv.tenant && { ...srv.tenant }, error: null });
  const table = (name) => {
    const q = {
      select: () => q, eq: () => q, limit: () => q,
      setHeader: () => { srv.fresh += 1; return q; },
      maybeSingle: async () => (name === 'tenants' ? (srv.read ? srv.read(row) : row()) : { data: null, error: null }),
      // An owner may read the row and not write it: no error, no row.
      update: (patch) => { srv.written.push(patch); const done = { data: null, error: null }; const u = { eq: () => u, select: () => Promise.resolve({ data: [], error: null }), then: (ok) => Promise.resolve(done).then(ok) }; return u; },
    };
    return q;
  };
  return {
    supabase: {
      from: table,
      rpc: async (fn, args) => {
        srv.calls.push([fn, args]);
        const answer = srv.next || (() => ({ data: null, error: null }));
        return answer(fn, args);
      },
    },
  };
});
vi.mock('../../context/AuthContext', () => {
  const currentUser = { id: 'u1', tenant_id: 'T1', roles: ['OWNER'] };
  return { useAuth: () => ({ currentUser, isOwner: true, hasPermission: () => true }) };
});
vi.mock('../../lib/shopTextStyle', () => ({ loadShopTextStyle: async () => {}, caseRow: (r) => r, NAME_FIELDS: {} }));

globalThis.React = React;
let dom; let root;
let shop = {};   // what the page sees of the shop, now
const text = () => document.body.textContent;
const all = (el = document.body) => el.childNodes.flatMap((c) => [c, ...all(c)]);
const settle = async () => { for (let i = 0; i < 15; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); }); };
const buttons = (name) => all().filter((n) => n.nodeName === 'BUTTON' && (n.textContent.trim() === name || n.getAttribute('aria-label') === name || (n.getAttribute('role') === 'radio' && n.textContent.startsWith(name))));
const press = async (name, which = 0) => {
  const el = buttons(name)[which];
  if (!el) throw new Error(`no button "${name}" in: ${text()}`);
  const props = el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
  if (props.disabled) throw new Error(`"${name}" is disabled`);
  await act(async () => { props.onClick?.({ preventDefault() {}, stopPropagation() {}, currentTarget: el, target: el }); });
  await settle();
};
async function open(Panel, tenant) {
  srv.tenant = { id: 'T1', name: 'Test Stores', plan: 'PRO', status: 'ACTIVE', business_type: 'RETAIL', sells: null, modules: {}, ...tenant };
  const { TenantProvider, useTenant } = await import('../../context/TenantContext.jsx');
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const Probe = () => { const now = useTenant(); Object.assign(shop, now); return now.currentTenant ? <Panel /> : null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><TenantProvider><Probe /></TenantProvider></MemoryRouter>); });
  await settle();
}
const answer = (over) => ({ applied: false, type: 'WHOLESALE', sells: null, show: ['vehicles'], hide: ['supermarket'], stay: ['inventory'], set_by_owner: ['payroll'], needs_plan: [], modules: { payroll: false }, ...over });

beforeEach(() => {
  dom = installMiniDom();
  Object.assign(srv, { calls: [], next: null, written: [], read: null, fresh: 0 });
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => { root?.unmount(); }); root = null; dom.cleanup(); vi.restoreAllMocks(); });

describe('Settings: kind of business', () => {
  const load = async () => (await import('./ModulesPanel.jsx')).default;
  const GROCERY = { sells: 'grocery', modules: { payroll: false, pos: false } };

  it('shows the kind, the switches that do something, and which the owner changed', async () => {
    await open(await load(), GROCERY);
    expect(text()).toContain('What you sellGrocery');
    for (const gone of ['Counter billing', 'Order pipeline', 'Tables', 'Item modifiers', 'Delivery channels', 'Nothing has changed']) expect(text()).not.toContain(gone);
    expect(text().match(/You changed this/g)).toHaveLength(1);
    expect(text().match(/Coming soon/g)).toHaveLength(2);
    expect(buttons('Restaurant')).toHaveLength(0);
  });

  it('asks first with the server\'s lists; Keep writes nothing, Change shows the server\'s answer', async () => {
    await open(await load(), GROCERY);
    srv.next = (_fn, a) => ({ data: answer({ applied: a.p_apply }), error: null });
    await press('Van / wholesale distribution');
    expect(srv.calls).toEqual([['change_business_type', { p_type: 'WHOLESALE', p_sells: null, p_apply: false }]]);
    for (const w of ['Change to Van / wholesale distribution?', 'Test Stores is a Shop, Grocery now.', 'Will showVehicles & routes', 'Will hideWeighing-scale labels', 'Stays as you set itStaff & payroll: off', 'No data is deleted', 'You can change back any time.']) expect(text()).toContain(w);
    await press('Keep as it is');
    expect(srv.calls).toHaveLength(1);
    expect(shop.businessType).toBe('RETAIL');

    await press('Van / wholesale distribution');
    await press('Change', buttons('Change').length - 1);
    expect(srv.calls.at(-1)).toEqual(['change_business_type', { p_type: 'WHOLESALE', p_sells: null, p_apply: true }]);
    expect(shop.businessType).toBe('WHOLESALE');
    expect(shop.isModuleOn('vehicles')).toBe(true);
    expect(shop.isModuleOn('payroll')).toBe(false);
    expect(text()).toContain('Changed. This is a Van / wholesale distribution now.');
    expect(srv.written).toEqual([]);
  });

  it('what you sell: chosen from eight, then the same question', async () => {
    await open(await load());
    expect(text()).toContain('Nothing has changed in your shop.');
    srv.next = (_fn, a) => ({ data: answer({ type: 'RETAIL', sells: a.p_sells, applied: a.p_apply, show: ['supermarket'], hide: ['manufacturing', 'vehicles'], set_by_owner: [], modules: {} }), error: null });
    await press('Choose');
    await press('Grocery');
    expect(text()).toContain('Change what you sell to Grocery?');
    await press('Change', buttons('Change').length - 1);
    expect(shop.currentTenant.sells).toBe('grocery');
    expect(shop.isModuleOn('vehicles')).toBe(false);
  });

  it('a refusal, or no change on the server, never says changed', async () => {
    await open(await load());
    srv.next = () => ({ data: null, error: { code: '42501', hint: 'NOT_OWNER', message: 'Only the owner of the shop can change this.' } });
    await press('Van / wholesale distribution');
    expect(text()).toContain('Only the owner of the shop can change this.');
    expect(text()).not.toContain('Change to Van');
    srv.next = (_fn, a) => (a.p_apply ? { data: null, error: { code: '22023', message: 'Not possible now.' } } : { data: answer(), error: null });
    await press('Van / wholesale distribution');
    await press('Change', buttons('Change').length - 1);
    expect(text()).toContain('Not possible now.');
    expect(text()).not.toContain('Changed.');
    expect(shop.businessType).toBe('RETAIL');
  });

  it('the connection is lost on Change: not said as saved, and Check again asks the server', async () => {
    await open(await load());
    srv.next = (_fn, a) => (a.p_apply ? { data: null, error: { message: 'TypeError: Failed to fetch' }, status: 0 } : { data: answer(), error: null });
    await press('Van / wholesale distribution');
    await press('Change', buttons('Change').length - 1);
    expect(text()).not.toContain('Changed.');
    srv.tenant.business_type = 'WHOLESALE';   // it had gone through
    await press(all().filter((n) => n.nodeName === 'BUTTON').map((n) => n.textContent.trim()).find((t) => /check/i.test(t)));
    expect(shop.businessType).toBe('WHOLESALE');
    expect(text()).toContain('Checked with the server');
  });

  const LOST = { data: null, error: { message: 'TypeError: Failed to fetch' }, status: 0 };
  const flipSwitch = async (name) => {
    const el = all().find((n) => n.getAttribute?.('aria-label') === name);
    const p = el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
    if (p.disabled) throw new Error(`"${name}" is disabled`);
    await act(async () => { p.onClick({ preventDefault() {}, stopPropagation() {} }); });
    await settle();
  };
  const picked = () => all().filter((n) => n.getAttribute?.('role') === 'radio' && n.getAttribute('aria-checked') === 'true').map((n) => n.textContent);
  const lostChange = async () => {
    srv.next = (_fn, a) => {
      if (!a.p_apply) return { data: answer(), error: null };
      srv.tenant.business_type = 'WHOLESALE';   // written, and the answer is lost
      return LOST;
    };
    await press('Van / wholesale distribution');
    await press('Change', buttons('Change').length - 1);
  };

  it.each(['Close', 'the X'])('no answer to Change, then %s: the shop is read again, and the warning stays until it is', async (how) => {
    await open(await load());
    await lostChange();
    expect(text()).not.toContain('is a Shop now');
    let arrive; srv.read = (row) => new Promise((r) => { arrive = () => r(row()); });
    if (how === 'Close') await press('Close', buttons('Close').findIndex((b) => b.textContent.trim() === 'Close'));
    else await press('Close', buttons('Close').findIndex((b) => b.textContent.trim() !== 'Close'));
    expect(srv.fresh).toBe(1);
    expect(text()).toContain("Couldn't confirm this change");
    expect(text()).not.toContain('Nothing has changed');
    expect(picked()).toEqual([]);
    await expect(flipSwitch('Vehicles & routes')).rejects.toThrow('is disabled');
    await act(async () => { arrive(); });
    await settle();
    expect(shop.businessType).toBe('WHOLESALE');
    expect(picked()[0]).toContain('Van / wholesale');
    expect(text()).toContain('Checked with the server');
    expect(text()).not.toContain("Couldn't confirm");
  });

  it('the read fails too: the warning stays, also after leaving the page and coming back', async () => {
    const Panel = await load();
    const ctl = {};
    const Page = () => { const [on, set] = React.useState(true); Object.assign(ctl, { show: set }); return on ? <Panel /> : null; };
    await open(Page);
    await lostChange();
    srv.read = () => ({ data: null, error: { code: '42501', message: 'read refused' } });
    await press('Close');
    expect(text()).toContain("Couldn't confirm this change");
    expect(text()).not.toContain('read refused');
    await act(async () => { ctl.show(false); });
    await act(async () => { ctl.show(true); });
    expect(text()).toContain("Couldn't confirm this change");
    expect(text()).not.toContain('Nothing has changed');
    srv.read = null;
    await press('Check again');
    expect(shop.businessType).toBe('WHOLESALE');
    expect(text()).not.toContain("Couldn't confirm");
  });

  it('no answer to a switch: read again at once, and said as the server has it', async () => {
    await open(await load());
    srv.next = () => { srv.tenant.modules = { vehicles: false }; return LOST; };
    await flipSwitch('Vehicles & routes');
    expect(shop.isModuleOn('vehicles')).toBe(false);
    expect(text()).toContain('Checked with the server');
    srv.next = () => LOST;   // this one never arrived
    await flipSwitch('Vehicles & routes');
    expect(shop.isModuleOn('vehicles')).toBe(false);
    expect(text()).toContain('The server does not hold this change. The switches show what the server has.');
    expect(text()).not.toContain('Your edits');
  });

  it('"Nothing has changed" only when it is true', async () => {
    await open(await load(), { modules: { vehicles: false } });
    expect(text()).toContain('You have not chosen what you sell.');
    expect(text()).not.toContain('Nothing has changed');
  });

  it('"Nothing has changed" is not said after Van and back', async () => {
    await open(await load());
    srv.next = (_fn, a) => ({ data: answer({ type: a.p_type, applied: a.p_apply, modules: {} }), error: null });
    for (const to of ['Van / wholesale distribution', 'Shop']) {
      await press(to);
      expect(picked()[0]).toContain(to);   // outlined behind the question
      await press('Change', buttons('Change').length - 1);
    }
    expect(shop.businessType).toBe('RETAIL');
    expect(text()).not.toContain('Nothing has changed');
  });

  it('a question without an answer never says it may have been saved', async () => {
    await open(await load());
    srv.next = () => LOST;
    await press('Van / wholesale distribution');
    expect(text()).toContain('The server did not answer. Nothing was changed. Try again.');
    expect(text()).not.toContain('may have been saved');
  });

  it('a server without the two functions: plain words', async () => {
    await open(await load());
    srv.next = () => ({ data: null, error: { code: 'PGRST202', message: 'Could not find the function public.change_business_type in the schema cache' }, status: 404 });
    await press('Van / wholesale distribution');
    await flipSwitch('Vehicles & routes');
    expect(text().match(/This is not available yet. Nothing was changed./g)).toHaveLength(2);
    expect(text()).not.toContain('Could not find');
  });

  it('a Services shop is told it cannot come back, before and in the question', async () => {
    await open(await load(), { business_type: 'SERVICES' });
    expect(text()).toContain('Your shop keeps Services.');
    expect(text().match(/Coming soon/g)).toHaveLength(1);
    srv.next = () => ({ data: answer({ type: 'RETAIL', show: ['vehicles'], hide: ['appointments'], needs_plan: ['vehicles'] }), error: null });
    await press('Shop');
    expect(text()).toContain('You cannot come back to Services for now.');
    expect(text()).not.toContain('You can change back any time.');
    expect(text()).toContain('Vehicles & routes (needs the Pro plan)');
  });

  it('one switch: saved at once, the server\'s answer shown; refused, it stays as it was', async () => {
    await open(await load(), GROCERY);
    srv.next = (_fn, a) => ({ data: { key: a.p_key, on: a.p_on, set_by_owner: true, needs_plan: ['vehicles'], modules: { payroll: false, vehicles: true } }, error: null });
    const flip = async (name) => {
      const el = all().find((n) => n.getAttribute?.('aria-label') === name);
      const p = el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
      await act(async () => { (p.onClick || p.onChange)({ target: { checked: true }, preventDefault() {}, stopPropagation() {} }); });
      await settle();
    };
    await flip('Vehicles & routes');
    expect(srv.calls).toEqual([['set_shop_switch', { p_key: 'vehicles', p_on: true }]]);
    expect(shop.isModuleOn('vehicles')).toBe(true);
    expect(text()).toContain('Vehicles & routes is on. It needs the Pro plan to show.');
    srv.next = () => ({ data: null, error: { code: '42501', message: 'Only the owner of the shop can change this.' } });
    await flip('Manufacturing');
    expect(shop.isModuleOn('manufacturing')).toBe(false);
    expect(text()).toContain('Only the owner of the shop can change this.');
  });

  it('a van route is open: said in the question, and Change cannot be pressed', async () => {
    await open(await load());
    const message = 'A van route is still open. Finish it first, then change.';
    srv.next = () => ({ data: answer({ type: 'RETAIL', sells: 'grocery', hide: ['vehicles'], blocked: { code: 'ROUTE_OPEN', message } }), error: null });
    await press('Choose');
    await press('Grocery');
    expect(text()).toContain(`This cannot be changed yet${message}`);
    await expect(press('Change', buttons('Change').length - 1)).rejects.toThrow('is disabled');
    expect(srv.calls).toHaveLength(1);
  });

  it('a van route is open: the Vehicles switch stays on and says why', async () => {
    await open(await load());
    srv.next = () => ({ data: null, error: { code: '22023', hint: 'ROUTE_OPEN', message: 'A van route is still open. Finish it first, then change.' } });
    const el = all().find((n) => n.getAttribute?.('aria-label') === 'Vehicles & routes');
    const p = el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
    await act(async () => { (p.onClick || p.onChange)({ target: { checked: false }, preventDefault() {}, stopPropagation() {} }); });
    await settle();
    expect(shop.isModuleOn('vehicles')).toBe(true);
    expect(text()).toContain('A van route is still open. Finish it first, then change.');
  });

  it('viewing another shop: refused here, nothing is sent for the wrong shop', async () => {
    await open(await load());
    sessionStorage.setItem('nexus_impersonating', 'true');
    await press('Van / wholesale distribution');
    expect(srv.calls).toEqual([]);
    expect(text()).toContain('This cannot be changed while viewing another shop.');
    sessionStorage.removeItem('nexus_impersonating');
  });
});
