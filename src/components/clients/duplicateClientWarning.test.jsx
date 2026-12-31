import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * Duplicate client warning on the two web entry points that add a client:
 * the Add Client page (ClientForm) and the counter sale quick add
 * (ClientPicker). Invented names only.
 */

const restInsert = vi.fn(async () => ({ error: null }));
vi.mock('../../lib/supabase', () => ({ restInsert: (...a) => restInsert(...a) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));

globalThis.React = React;

let dom; let root; let act;
beforeEach(async () => {
  dom = installMiniDom();
  // The Add Client page has <select>s; react-dom reads select.options, which
  // the mini DOM does not have. Give selects their <option> children.
  const make = dom.document.createElement.bind(dom.document);
  dom.document.createElement = (tag, ...rest) => {
    const el = make(tag, ...rest);
    if (String(tag).toLowerCase() === 'select') {
      Object.defineProperty(el, 'options', { get() { return el.childNodes.filter((c) => c.nodeName === 'OPTION'); } });
    }
    return el;
  };
  ({ act } = await import('react'));
  restInsert.mockClear();
});
afterEach(async () => {
  await act(async () => root?.unmount());
  root = null;
  dom.cleanup();
});

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const text = () => dom.document.body.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const ev = { preventDefault() {}, stopPropagation() {} };
const click = async (el) => act(async () => { await props(el).onClick(ev); });
const button = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);
const buttonLabel = (t) => find((n) => n.nodeName === 'BUTTON' && n.getAttribute?.('aria-label') === t);
const type = async (el, value) => act(async () => { props(el).onChange({ target: { value } }); });
const dialog = () => find((n) => n.getAttribute?.('role') === 'dialog');
const mount = async (ui) => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(ui); });
};

const existing = [
  { id: 'c1', tenant_id: 't1', name: 'Kaveri Caterers', phone: '97422 58106', address: 'Market Road', outstanding_balance: 4150 },
  { id: 'c2', tenant_id: 't1', name: 'Sri Ganesh Stores', phone: '99001 45276', outstanding_balance: 860 },
  { id: 'c3', tenant_id: 't1', name: 'Gone Away', phone: '', deleted_at: '2026-12-01T00:00:00Z' },
];

describe('Add Client page', () => {
  const setup = async ({ client = null } = {}) => {
    const { default: ClientForm } = await import('./ClientForm');
    const addClient = vi.fn(async () => ({ success: true, error: null }));
    const updateClient = vi.fn(async () => ({ success: true, error: null }));
    const onOpenClient = vi.fn();
    const onSaved = vi.fn();
    await mount(<ClientForm client={client} clients={existing} tenantId="t1" addClient={addClient} updateClient={updateClient}
      onCancel={() => {}} onSaved={onSaved} onOpenClient={onOpenClient} />);
    return { addClient, updateClient, onOpenClient, onSaved };
  };
  const nameInput = () => find((n) => n.nodeName === 'INPUT' && n.getAttribute('placeholder') === 'Business or client name');
  const phoneInput = () => find((n) => n.nodeName === 'INPUT' && n.getAttribute('placeholder') === 'Mobile number');
  const submit = async () => act(async () => { await props(find((n) => n.nodeName === 'FORM')).onSubmit(ev); });

  it('shows the warning on Add client and does not save', async () => {
    const s = await setup();
    await type(nameInput(), '  kaveri   caterers ');
    await type(phoneInput(), '+91 97422 58106');
    await submit();
    expect(dialog()).toBeTruthy();
    expect(text()).toContain('Kaveri Caterers is already in your clients');
    expect(text()).toContain('Same name and phone number as the client you are adding.');
    expect(text()).toContain('Same name');
    expect(text()).toContain('Same phone');
    expect(text()).toContain('₹4,150');
    expect(button('Open Kaveri Caterers')).toBeTruthy();
    expect(s.addClient).not.toHaveBeenCalled();
  });

  it('Add anyway saves as today', async () => {
    const s = await setup();
    await type(nameInput(), 'Kaveri Caterers');
    await submit();
    await click(button('Add anyway'));
    expect(s.addClient).toHaveBeenCalledTimes(1);
    expect(s.addClient.mock.calls[0][0].name).toBe('Kaveri Caterers');
    expect(s.onSaved).toHaveBeenCalledWith('added', expect.objectContaining({ name: 'Kaveri Caterers' }));
    expect(dialog()).toBeFalsy();
  });

  it('Open leaves without saving and opens that client', async () => {
    const s = await setup();
    await type(nameInput(), 'Kaveri Caterers');
    await submit();
    await click(button('Open Kaveri Caterers'));
    expect(s.addClient).not.toHaveBeenCalled();
    expect(s.onOpenClient).toHaveBeenCalledWith(existing[0]);
  });

  it('Close goes back to the form with nothing lost', async () => {
    const s = await setup();
    await type(nameInput(), 'Kaveri Caterers');
    await type(phoneInput(), '12345');
    await submit();
    await click(buttonLabel('Close'));
    expect(dialog()).toBeFalsy();
    expect(nameInput().value ?? props(nameInput()).value).toBe('Kaveri Caterers');
    expect(props(phoneInput()).value).toBe('12345');
    expect(s.addClient).not.toHaveBeenCalled();
  });

  it('lists two matches, each with its own Open, Add anyway below', async () => {
    const s = await setup();
    await type(nameInput(), 'Kaveri Caterers');
    await type(phoneInput(), '9900145276');
    await submit();
    expect(text()).toContain('2 clients look like this one');
    expect(buttonLabel('Open Kaveri Caterers')).toBeTruthy();
    expect(buttonLabel('Open Sri Ganesh Stores')).toBeTruthy();
    await click(buttonLabel('Open Sri Ganesh Stores'));
    expect(s.onOpenClient).toHaveBeenCalledWith(existing[1]);
    expect(s.addClient).not.toHaveBeenCalled();
  });

  it('saves straight away when nothing matches, and ignores deleted clients', async () => {
    const s = await setup();
    await type(nameInput(), 'Gone Away');
    await submit();
    expect(dialog()).toBeFalsy();
    expect(s.addClient).toHaveBeenCalledTimes(1);
  });

  it('never warns when editing', async () => {
    const s = await setup({ client: existing[1] });
    await type(nameInput(), 'Kaveri Caterers');
    await submit();
    expect(dialog()).toBeFalsy();
    expect(s.updateClient).toHaveBeenCalledTimes(1);
  });
});

describe('Counter sale quick add', () => {
  const setup = async () => {
    const { default: ClientPicker } = await import('../../pages/sales/components/pos/ClientPicker');
    const onSelect = vi.fn();
    const onAdded = vi.fn();
    await mount(<ClientPicker clients={existing} selectedId="WALKIN" onSelect={onSelect} open onOpenChange={() => {}}
      currentTenantId="t1" onAdded={onAdded} />);
    await click(find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === 'Add new customer'));
    await type(find((n) => n.getAttribute?.('aria-label') === 'Customer name'), 'sri ganesh stores');
    await type(find((n) => n.getAttribute?.('aria-label') === 'Phone number'), '12345');
    return { onSelect, onAdded };
  };

  it('shows the warning on Save and select and does not insert', async () => {
    await setup();
    await click(button('Save and select'));
    expect(text()).toContain('Sri Ganesh Stores is already in your clients');
    expect(button('Use Sri Ganesh Stores on this bill')).toBeTruthy();
    expect(restInsert).not.toHaveBeenCalled();
  });

  it('the main action puts the existing client on the bill without saving', async () => {
    const s = await setup();
    await click(button('Save and select'));
    await click(button('Use Sri Ganesh Stores on this bill'));
    expect(restInsert).not.toHaveBeenCalled();
    expect(s.onAdded).not.toHaveBeenCalled();
    expect(s.onSelect).toHaveBeenCalledWith('c2');
  });

  it('Add anyway inserts and selects the new client as today', async () => {
    const s = await setup();
    await click(button('Save and select'));
    await click(button('Add anyway'));
    expect(restInsert).toHaveBeenCalledTimes(1);
    expect(restInsert.mock.calls[0][1]).toMatchObject({ name: 'sri ganesh stores', phone: '12345', tenant_id: 't1' });
    expect(s.onAdded).toHaveBeenCalledTimes(1);
    expect(s.onSelect).toHaveBeenCalledWith(restInsert.mock.calls[0][1].id);
  });
});
