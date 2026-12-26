import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/** The account sheet: four choices as approved; a fifth, the report's own days, only when a report opens it. */
vi.mock('react-dom', async (real) => ({ ...(await real()), createPortal: (n) => n }));
vi.mock('../ui/button', () => ({ Button: ({ children, onClick }) => <button type="button" onClick={onClick}>{children}</button> }));
vi.mock('../ui/SidePanel', () => ({ CloseButton: ({ onClick }) => <button type="button" onClick={onClick}>Close</button> }));
globalThis.React = React;

const rows = [
  { id: 'a', date: '2026-11-20', type: 'SALE', description: 'Bill A', debit: 100, credit: 0, balance: 100 },
  { id: 'b', date: '2026-12-05', type: 'SALE', description: 'Bill B', debit: 50, credit: 0, balance: 150 },
  { id: 'c', date: '2026-12-20', type: 'PAYMENT', description: 'Paid C', debit: 0, credit: 30, balance: 120 },
];
const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];
const choices = () => all(dom.container).filter((n) => n.getAttribute?.('role') === 'radio');
const chosen = () => choices().find((n) => String(n.getAttribute('aria-checked')) === 'true').textContent;
const text = () => dom.container.textContent;

let dom; let root; let opened;
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; opened = [];
  window.open = (url) => { opened.push(decodeURIComponent(url)); };
  root = (await import('react-dom/client')).createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });
async function show(more) {
  const { default: Sheet } = await import('./StatementViewer');
  await act(async () => root.render(<Sheet open client={{ name: 'Test client', phone: '' }} rows={rows} today="2026-12-25" onClose={() => {}} {...more} />));
}
const press = async (label) => act(async () => props(all(dom.container).find((n) => n.nodeName.toLowerCase() === 'button' && n.textContent.includes(label))).onClick());

it('from the account page: the four choices, opened on the page\'s own', async () => {
  await show({ initialRange: 'ALL' });
  expect(choices().map((n) => n.textContent)).toEqual(['Month', '3 months', 'This FY', 'All']);
  expect(chosen()).toBe('All');
  expect(text()).toContain('All entries to');
});

it('from a report: its own days first, up to its last day; the others stay as they are', async () => {
  await show({ period: { start: '2026-12-01', end: '2026-12-10' } });
  expect(choices().map((n) => n.textContent)).toEqual(['Report period', 'Month', '3 months', 'This FY', 'All']);
  expect(chosen()).toBe('Report period');
  expect(text()).toContain('Bill B');
  expect(text()).not.toContain('Bill A');
  expect(text()).not.toContain('Paid C');
  expect(text()).toContain('₹150.00');   // the balance on the last day, not today's
  await press('Share');
  expect(opened[0]).toMatch(/1 Dec 2026 to 10 Dec 2026/);
  expect(opened[0]).toContain('Balance due: ₹150');
  await press('All');
  expect(text()).toContain('Paid C');
  expect(text()).toContain('₹120.00');
});

it('a customer in credit: "Balance" and "Cr", never "due" or a minus, on the sheet and in the message', async () => {
  await show({ initialRange: 'ALL', rows: [...rows, { id: 'd', date: '2026-12-22', type: 'PAYMENT', description: 'Paid D', debit: 0, credit: 240, balance: -120 }] });
  expect(text()).toContain('Balance₹120.00 Cr');
  expect(text()).toContain('240.00120.00 Cr');   // the last row: received, balance
  expect(text()).not.toMatch(/[-−]₹?\d/);
  expect(text()).not.toContain('Balance due');
  await press('Share');
  expect(opened[0]).toContain('Balance: ₹120 Cr');
});

it('nothing on the sheet speaks of the redesign', async () => {
  await show({});
  expect(text()).not.toMatch(/redesign/i);
});
