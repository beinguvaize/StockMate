import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { calm } from '../../test/calm';
import { buildPayRun } from '../../lib/payRun';
/** Two pages back can go from one employee to another: an open dialog stays with the one it was opened for. */
globalThis.React = React;
const S = vi.hoisted(() => ({ saves: [], told: [], edits: [], dels: [] }));
const staff = [{ id: 'a', name: 'Staff A', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 15000, position: 'Cashier' }, { id: 'b', name: 'Staff B', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 9000, position: 'Helper' }];
const run = buildPayRun({ employees: staff, attendance: {}, records: [], from: '2026-11-01', to: '2026-11-30' });
const DATA = { period: '2026-11', run, alreadyPaidRuns: [], mustConfirm: false };
vi.mock('../../lib/supabase', () => { const px = new Proxy(() => px, { get: (_t, k) => (k === 'then' ? (ok, no) => Promise.resolve({ data: [], error: null }).then(ok, no) : () => px) }); return { supabase: { from: () => px, auth: { getSession: async () => ({ data: {} }) } } }; });
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => S.told.push(t) }) }));
vi.mock('../../hooks/usePayroll', () => { const p = { payrollRecords: [], payrollPaymentMethods: {}, loading: false, refetch() { S.read += 1; }, addEmployee() {}, deletePayrollRecord() {}, updateEmployee: async (e) => { S.edits.push([e.id, e.name]); return { success: true }; }, deleteEmployee: async (id) => { S.dels.push(id); return S.del ? S.del() : { success: true }; }, processPayroll: async (r) => { S.saves.push(r.items.map((i) => [i.employeeId, i.netPay])); return S.save ? S.save() : { success: true }; } }; return { usePayroll: () => ({ ...p, employees: S.staff }) }; });
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ users: [] }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => '' }));
vi.mock('../../hooks/usePayRunPreview', () => ({ usePayRunPreview: () => S.preview }));
vi.mock('../../lib/payRunClient', async (o) => ({ ...(await o()), fetchPayRun: async () => S.preview.data }));
vi.mock('../../lib/rustcore/payrollShadow', () => ({ shadowPayRun() {} }));
vi.mock('../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (t, el = document.body, out = []) => { for (const c of el.childNodes || []) if (c.nodeType === 1) { if (t(props(c), c)) out.push(c); find(t, c, out); } return out; };
const btn = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const click = async (el) => { expect(el).toBeTruthy(); await act(async () => { props(el).onClick({ stopPropagation() {}, preventDefault() {} }); }); await wait(20); };
let dom; let root;
beforeEach(async () => {
  Object.assign(S, { saves: [], told: [], edits: [], dels: [], read: 0, save: null, del: null, staff, preview: { data: DATA, loading: false, error: null, reload() {} } });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; vi.spyOn(console, 'error').mockImplementation(() => {});
  const R = await import('react-router-dom'); const { createRoot } = await import('react-dom/client'); const { default: Page } = await import('./EmployeeProfile.jsx');
  const Out = () => { S.go = R.useNavigate(); S.path = R.useLocation().pathname; return null; }; root = createRoot(dom.container);
  await act(async () => { root.render(<R.MemoryRouter initialEntries={['/payroll/employee/a?month=2026-11', '/payroll', '/payroll/employee/b?month=2026-11']} initialIndex={2}><Out /><R.Routes><R.Route path="/payroll/employee/:employeeId" element={<Page />} /><R.Route path="*" element={<p>list</p>} /></R.Routes></R.MemoryRouter>); }); await wait();
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });
const jump = async () => { await act(async () => S.go(-2)); await wait(); };
const dialogs = () => find((p) => p.role === 'dialog' || p.role === 'alertdialog').length;
const payNow = () => find((_p, el) => el.nodeName === 'BUTTON' && /^Pay ₹/.test(el.textContent)).at(-1);

it('"Pay" open for the second: closed on the first one\'s page, nothing paid', async () => {
  await click(btn(/^Pay now/)); expect(payNow()).toBeTruthy(); await jump();
  expect(document.body.textContent).toMatch(/Staff A/); expect(dialogs()).toBe(0); expect(S.saves).toEqual([]);
});
it('a pay on its way for the second and then refused is said by name, and not in a dialog of the first', async () => {
  let come; S.save = () => new Promise((r) => { come = () => r({ success: false, error: { code: 'P0001', message: 'the day is closed' } }); });
  await click(btn(/^Pay now/)); await click(payNow()); await jump(); await act(async () => come()); await wait();
  expect(S.saves).toHaveLength(1); expect(dialogs()).toBe(0); expect(document.body.textContent).not.toMatch(/the day is closed/);
  expect(S.told.join('|')).toMatch(/^Pay to Staff B: not done\. the day is closed/);
});
it('details typed for the second are not in the first one\'s form', async () => {
  await click(btn(/^\s*Edit details/)); const n = find((p, el) => el.nodeName === 'INPUT' && p.value === 'Staff B')[0];
  await act(async () => props(n).onChange({ target: { value: 'Typed for B' } })); await jump();
  expect(find((p, el) => el.nodeName === 'INPUT' && p.value === 'Typed for B')).toEqual([]); expect(S.edits).toEqual([]);
});

const OK = { success: true }; const NO = { success: false, error: { code: 'P0001', message: 'the day is closed' } }; const LOST = { success: false, error: new TypeError('Failed to fetch') };
const askDelete = async () => { await click(btn(/^···/)); await click(find((p, el) => p.role === 'menuitem' && /^Delete employee/.test(el.textContent))[0]); await click(btn(/^Delete employee$/)); };
/** Sent for the second, the page left for the first with "Pay" open there, and only then the answer. */
const lateDelete = async (answer) => {
  let come; S.del = () => new Promise((r) => { come = () => r(answer); });
  await askDelete(); expect(S.dels).toEqual(['b']); await jump(); await click(btn(/^Pay now/)); expect(payNow()).toBeTruthy();
  await act(async () => come()); await wait();
  expect(S.path).toBe('/payroll/employee/a'); expect(payNow()).toBeTruthy();
};
it('deleted after the page was left: said by name, and the other page stays with its open dialog', async () => {
  await lateDelete(OK); expect(S.told).toEqual(['Staff B was removed from the staff list.']);
});
it('deleted, and the same one opened again before the answer: the page is read again', async () => {
  let come; S.del = () => new Promise((r) => { come = () => r(OK); });
  await askDelete(); await jump(); await act(async () => S.go('/payroll/employee/b?month=2026-11')); await wait();
  expect(S.read).toBe(0); await act(async () => come()); await wait(); expect(S.read).toBe(1);
});
it('a delete refused after the page was left is said by name', async () => {
  await lateDelete(NO); expect(S.told).toEqual([expect.stringMatching(/^Delete employee Staff B: not done\. the day is closed/)]);
});
it('a delete without an answer after the page was left: said that it may have gone through', async () => {
  await lateDelete(LOST); expect(S.told).toEqual([expect.stringMatching(/^Delete employee Staff B: .*It may have gone through/)]);
});
it('deleted on the page itself: the staff list opens; refused: the dialog says it, no notice', async () => {
  S.del = async () => NO; await askDelete(); expect(document.body.textContent).toMatch(/Not deleted: the day is closed/); expect(S.told).toEqual([]);
  S.del = null; await click(btn(/^Try again/)); await wait(); expect(S.path).toBe('/payroll');
});
