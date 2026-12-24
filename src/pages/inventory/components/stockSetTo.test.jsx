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
async function setTo(count, onConfirm) {
  const { default: StockAdjustModal } = await import('./StockAdjustModal');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<StockAdjustModal product={{ id: 'p1', name: 'Rice', unit: 'kg' }} tenantId="t1" currentStock={50} onConfirm={onConfirm} onClose={() => {}} />); });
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
