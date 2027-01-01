import { it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';

/** A warehouse the server refuses to close (20270314): its sentence is shown and the branch stays. */
const SAID = 'Annexe still holds stock: Rice (12.5). Move it to another place first (Inventory, Transfer stock), then delete it.';
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', currentTenant: { id: 'T1', plan: 'PRO' } }) }));
vi.mock('../../hooks/useInventory', () => ({
  useInventory: () => ({
    inventoryLocations: [{ id: 'w1', name: 'Godown' }, { id: 'w2', name: 'Annexe' }],
    deleteLocation: async () => ({ error: { code: 'P0001', hint: 'WAREHOUSE_HOLDS_STOCK', message: SAID } }),
  }),
}));

globalThis.React = React;
let dom; let root;
const all = (el = document.body) => el.childNodes.flatMap((c) => [c, ...all(c)]);
const press = async (name) => {
  const el = all().find((n) => n.nodeName === 'BUTTON' && (n.textContent.trim() === name || n.getAttribute('aria-label') === name));
  await act(async () => { el[Object.keys(el).find((k) => k.startsWith('__reactProps'))].onClick({ preventDefault() {}, currentTarget: el, target: el }); });
  await act(async () => { await new Promise((r) => { setTimeout(r, 10); }); });
};
beforeEach(() => { dom = installMiniDom(); vi.spyOn(console, 'error').mockImplementation(() => {}); });
afterEach(async () => { await act(async () => { root.unmount(); }); dom.cleanup(); vi.restoreAllMocks(); });

it('shows what to do first, and keeps the question open', async () => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: LocationsPanel } = await import('./LocationsPanel.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><LocationsPanel /></MemoryRouter>); });
  await press('Delete Annexe');
  await press('Delete branch');
  expect(document.body.textContent).toContain(SAID);
  expect(document.body.textContent).toContain('Delete Annexe?');
});
