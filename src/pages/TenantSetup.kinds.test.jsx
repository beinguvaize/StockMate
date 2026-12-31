import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../test/miniDom';

/** Sign-up, step 2: the kind of business, and what a Shop sells. */
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: [] }, logout: () => {} }) }));
vi.mock('../lib/supabase', () => ({ supabase: { auth: { getSession: async () => ({ data: { session: { access_token: 't' } } }) } } }));
vi.mock('../lib/nav', () => ({ goHref: vi.fn() }));

globalThis.React = React;
let dom; let root; let sent;
const text = () => document.body.textContent;
const all = (el = document.body) => el.childNodes.flatMap((c) => [c, ...all(c)]);
const propsOf = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const settle = async () => { for (let i = 0; i < 6; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 2)); }); };
const find = (name) => all().find((n) => n.nodeName === 'BUTTON' && n.textContent.trim().startsWith(name));
const press = async (name) => {
  const el = find(name);
  if (!el) throw new Error(`no button "${name}" in: ${text()}`);
  const p = propsOf(el);
  if (p.disabled) throw new Error(`"${name}" is disabled`);
  const ev = { preventDefault() {}, currentTarget: el, target: el };
  await act(async () => {
    if (p.type === 'submit') await propsOf(all().find((n) => n.nodeName === 'FORM')).onSubmit(ev);
    else p.onClick(ev);
  });
  await settle();
};
const type = async (label, value) => {
  const el = all().find((n) => n.nodeName === 'INPUT' && (n.getAttribute('aria-label') === label || n.getAttribute('id') === label));
  await act(async () => { propsOf(el).onChange({ target: { value } }); });
};
const toStep2 = () => press('Continue with');
const finish = async () => {
  await type('Business name', 'Test Shop'); await press('Continue');
  await type('Phone', '9000000000'); await press('Continue');
  for (const [k, v] of [['line1', '1 Road'], ['area', 'Area'], ['city', 'Kochi'], ['pin', '682001']]) await type(`addr-${k}`, v);
  await press('Continue');
  await press('Kerala');
  await press('Create');
};

beforeEach(async () => {
  dom = installMiniDom(); sent = [];
  globalThis.fetch = async (_url, init) => { sent.push(JSON.parse(init.body)); return new Response('{"id":"T1"}', { status: 200 }); };
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: TenantSetup } = await import('./TenantSetup.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><TenantSetup /></MemoryRouter>); });
});
afterEach(async () => { await act(async () => { root.unmount(); }); dom.cleanup(); vi.restoreAllMocks(); });

describe('sign-up: kind of business', () => {
  it('four kinds, two of them not yet', async () => {
    await toStep2();
    for (const w of ['Shop', 'Van / wholesale distribution', 'Restaurant', 'Services']) expect(text()).toContain(w);
    expect(text().match(/Coming soon/g)).toHaveLength(2);
    expect(find('Restaurant')).toBeUndefined();
    expect(find('Services')).toBeUndefined();
    expect(text()).not.toContain('Vehicles and routes are free');
  });

  it('Van / wholesale: the plan note, no second question, and that is what is sent', async () => {
    await toStep2();
    await press('Van / wholesale');
    expect(text()).toContain('Vehicles and routes are free to use in your 60-day trial. After that they need the Pro plan.');
    await press('Continue');
    expect(text()).toContain('Step 3 of 6');
    await finish();
    expect(sent).toHaveLength(1);
    expect(sent[0]).toMatchObject({ businessType: 'WHOLESALE', sells: null, businessName: 'Test Shop' });
  });

  it('Shop: asked what it sells inside step 2, and Back goes one question at a time', async () => {
    await toStep2();
    await press('Continue');
    expect(text()).toContain('What do you sell?');
    expect(text()).toContain('Step 2 of 6');
    expect(propsOf(find('Continue')).disabled).toBe(true);
    await press('Grocery');
    for (const w of ['Grocery starts with', 'Shown: weighing-scale labels', 'Hidden: vehicles and routes, manufacturing']) expect(text()).toContain(w);
    await press('Other');
    expect(text()).not.toContain('starts with');
    await press('Back');
    expect(text()).toContain('What kind of business is it?');
    await press('Continue');
    await press('Grocery');
    await press('Continue');
    expect(text()).toContain('Step 3 of 6');
    await press('Back');
    expect(text()).toContain('What do you sell?');
    await press('Continue');
    await finish();
    expect(sent[0]).toMatchObject({ businessType: 'RETAIL', sells: 'grocery' });
  });

  it('Skip forgets a choice; changing to Van afterwards sends no goods', async () => {
    await toStep2();
    await press('Continue');
    await press('Bakery');
    await press('Skip');
    expect(text()).toContain('Step 3 of 6');
    await finish();
    expect(sent[0]).toMatchObject({ businessType: 'RETAIL', sells: null });
  });
});
