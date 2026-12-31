import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * "Set to" sends a difference, so it must be worked out from the stock the
 * server has now, not from the figure on screen. Made-up figures.
 */
const server = { balances: [], productStock: 0, fail: null };
vi.mock('../../../lib/supabase', () => ({
  supabase: {
    from: (table) => {
      const b = {
        select: () => b, eq: () => b, not: () => b, order: () => b, limit: () => b,
        single: () => Promise.resolve(server.fail ? { data: null, error: { message: server.fail } } : { data: { stock: server.productStock }, error: null }),
        then: (res, rej) => Promise.resolve(
          table !== 'inventory_balances' ? { data: [], error: null }
            : server.fail ? { data: null, error: { message: server.fail } }
              : { data: server.balances.map((quantity) => ({ quantity })), error: null },
        ).then(res, rej),
      };
      return b;
    },
  },
}));
vi.mock('../../../components/ui/Dialog', () => ({
  default: ({ title, children, footer }) => <div role="dialog"><h2>{title}</h2>{children}{footer}</div>,
}));

let dom; let root; let act;
beforeEach(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  const make = dom.document.createElement.bind(dom.document);
  dom.document.createElement = (tag) => {
    const el = make(tag);
    if (String(tag).toLowerCase() === 'select') Object.defineProperty(el, 'options', { get() { return el.childNodes.filter((c) => c.nodeName === 'OPTION'); } });
    return el;
  };
  ({ act } = await import('react'));
  Object.assign(server, { balances: [], productStock: 0, fail: null });
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const text = () => dom.document.body.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const button = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);

/** The dialog with the screen showing 50; `count` typed under "Set to", then saved. */
async function setTo(count, onConfirm, onReread) {
  const { default: StockAdjustModal } = await import('./StockAdjustModal');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<StockAdjustModal product={{ id: 'p1', name: 'Rice', unit: 'kg' }} tenantId="t1" currentStock={50} onConfirm={onConfirm} onClose={() => {}} onReread={onReread} />); });
  await act(async () => { props(find((n) => n.nodeName === 'INPUT' && n.getAttribute('id') === 'adj-qty')).onChange({ target: { value: String(count) } }); });
  await act(async () => { props(find((n) => n.nodeName === 'SELECT')).onChange({ target: { value: 'Physical stock count' } }); });
  await act(async () => { await props(button('Save adjustment')).onClick(); });
}
/** The server applies the difference, after `also` (a sale from another till) has landed. */
const serverAdds = (also = 0) => vi.fn(async (_id, delta) => { server.balances = [server.balances.reduce((s, q) => s + q, 0) - also + delta]; return { error: null }; });

describe('Adjust stock, Set to', () => {
  it('sends the difference from the server stock, not from the stale figure on screen', async () => {
    server.balances = [60, 10];
    const save = serverAdds();
    await setTo(80, save);
    expect(save.mock.calls[0][1]).toBe(10);
    expect(text()).toContain('is now 80 KG');
  });

  it('a product with no balance row is read from the product', async () => {
    server.productStock = 70;
    const save = vi.fn(async () => ({ error: null }));
    await setTo(80, save);
    expect(save.mock.calls[0][1]).toBe(10);
  });

  it('no difference: saves nothing and has the list read again', async () => {
    server.balances = [70];
    const save = vi.fn();
    const reread = vi.fn();
    await setTo(70, save, reread);
    expect(save).not.toHaveBeenCalled();
    expect(text()).toContain('nothing was changed');
    expect(reread).toHaveBeenCalledTimes(1);
  });

  it('saves nothing when the stock cannot be read, and says why', async () => {
    server.fail = 'TypeError: Failed to fetch';
    const save = vi.fn(async () => ({ error: null }));
    await setTo(80, save);
    expect(save).not.toHaveBeenCalled();
    expect(text()).toContain('Could not check the current stock, nothing was changed');
    expect(text()).toContain('Failed to fetch');
    expect(text()).not.toContain('Stock updated');
  });

  it('shows the figure the server has after the save, not the one typed', async () => {
    server.balances = [70];
    await setTo(80, serverAdds(2));
    expect(text()).toContain('is now 78 KG');
  });

  it('says so when the new figure cannot be read after saving', async () => {
    server.balances = [70];
    await setTo(80, vi.fn(async () => { server.fail = 'down'; return { error: null }; }));
    expect(text()).toContain('Stock updated');
    expect(text()).toContain('The new figure could not be read');
    expect(text()).not.toContain('is now');
  });

  it('a save kept on this device gives no figure', async () => {
    server.balances = [70];
    await setTo(80, vi.fn(async () => ({ error: null, queued: true })));
    expect(text()).toContain('saved on this device');
    expect(text()).not.toContain('is now');
  });
});

/** Add or Remove `qty` with 50 on screen; the list reloads before the dialog answers, as on the page. */
async function addOrRemove(kind, qty, { cost, queued = false, also = 0 } = {}) {
  const { default: StockAdjustModal } = await import('./StockAdjustModal');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  server.balances = [50];
  const save = vi.fn(async (_id, delta) => {
    if (queued) return { error: null, queued: true };
    server.balances = [50 + delta - also];
    root.render(show(server.balances[0]));
    return { error: null };
  });
  const show = (current) => <StockAdjustModal product={{ id: 'p1', name: 'Rice', unit: 'kg' }} tenantId="t1" currentStock={current} onConfirm={save} onClose={() => {}} />;
  await act(async () => { root.render(show(50)); });
  await act(async () => { props(find((n) => n.nodeName === 'BUTTON' && n.getAttribute('role') === 'radio' && n.textContent.startsWith(kind))).onClick(); });
  await act(async () => { props(find((n) => n.nodeName === 'INPUT' && n.getAttribute('id') === 'adj-qty')).onChange({ target: { value: String(qty) } }); });
  await act(async () => { props(find((n) => n.nodeName === 'SELECT')).onChange({ target: { value: 'Physical stock count' } }); });
  if (cost) await act(async () => { props(find((n) => n.nodeName === 'INPUT' && n.getAttribute('id') === 'adj-cost')).onChange({ target: { value: cost } }); });
  await act(async () => { await props(button('Save adjustment')).onClick(); });
  return save;
}

describe('Adjust stock, Add and Remove', () => {
  it.each([
    ['Add', 5, {}, [['p1', 5, 'Physical stock count', undefined, undefined]], 55],
    ['Add', 5, { cost: '12.5' }, [['p1', 5, 'Physical stock count', undefined, 12.5]], 55],
    ['Remove', 5, {}, [['p1', -5, 'Physical stock count', undefined, undefined]], 45],
  ])('%s %i %o: sends what it sent before and says the server figure', async (kind, qty, opts, sent, after) => {
    const save = await addOrRemove(kind, qty, opts);
    expect(save.mock.calls).toEqual(sent);
    expect(text()).toContain(`is now ${after} KG`);
  });

  it('shows what the server has when something else moved the stock', async () => {
    await addOrRemove('Add', 5, { also: 2 });
    expect(text()).toContain('is now 53 KG');
  });

  it('kept on this device: no figure', async () => {
    await addOrRemove('Add', 5, { queued: true });
    expect(text()).toContain('saved on this device');
    expect(text()).not.toContain('is now');
  });
});

describe('Set to the figure the server already has', () => {
  it('sends nothing and says so', async () => {
    server.balances = [30, 50];
    const save = vi.fn(async () => ({ error: null }));
    await setTo(80, save);
    expect(save).not.toHaveBeenCalled();
    expect(text()).toContain('Stock is already 80 KG, nothing was changed');
    expect(text()).not.toContain('Stock updated');
  });

  it('a difference of float dust is none', async () => {
    server.balances = [0.1, 0.2];
    const save = vi.fn(async () => ({ error: null }));
    await setTo(0.3, save);
    expect(save).not.toHaveBeenCalled();
  });
});
