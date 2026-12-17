import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

/**
 * Plan-ended lock (20270210): every write a screen can start must be either
 * GATED (the file uses the lock: usePlanLock / Lockable / guard / blocked /
 * held) or on the OPEN list below with the reason it stays open.
 *
 * A new screen that calls an entry write, or writes to the database itself,
 * without either fails here. Fix it by gating the action (guard / Lockable on
 * the button, blocked() at Save) or, if it must stay open while locked, add it
 * to the OPEN list with the reason.
 *
 * The server refuses a locked write anyway (PLAN-03 opens the poster); this
 * is about the screen never starting one, and never losing typed work.
 */

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const walk = (d) => fs.readdirSync(d, { withFileTypes: true })
  .flatMap((e) => (e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]));
const UI = ['src/pages', 'src/components']
  .flatMap((d) => walk(path.join(ROOT, d)))
  .filter((f) => /\.(js|jsx)$/.test(f) && !/\.test\.|[\\/]dev[\\/]/.test(f))
  .map((f) => path.relative(ROOT, f).split(path.sep).join('/'));

/** Hook functions that write a plan-locked table (the 20270210 list). */
const ENTRY_WRITES = [
  // sales, invoices, estimates, orders, kitchen, tables
  'processSalesReturn', 'createOrder', 'updateOrder', 'advanceStatus', 'deleteOrder', 'createTicket',
  'openTab', 'saveTab', 'settleTab', 'transferTab', 'mergeTabs', 'resolveTillBill', 'recordVanSale',
  // purchases, expenses, stock, products
  'addExpense', 'updateExpense', 'deleteExpense', 'addRecurringTemplate', 'setRecurringActive',
  'deleteRecurringTemplate', 'adjustStock', 'addProduct', 'updateProduct', 'addProductWithOpeningStock', 'deleteProduct', 'loadVan', 'unloadVan',
  // people
  'addClient', 'updateClient', 'deleteClient', 'addSupplier', 'updateSupplier', 'deleteSupplier',
  'addEmployee', 'updateEmployee', 'deleteEmployee', 'deletePayrollRecord', 'processPayroll', 'addUser', 'deleteUser',
  // manufacturing, appointments, routes, day book, ledgers
  'createBom', 'createProductionOrder', 'completeOrder', 'setProducedQty', 'setPlannedQty',
  'updateStopStatus', 'reconcileRoute', 'markFailedDelivery', 'dispatchRoute',
  'updateDayBook', 'addTxn', 'transfer', 'payEMI',
];

/** Open by design while locked (or not a plan-locked write at all). */
const OPEN = {
  'src/pages/AdminPanel.jsx': 'platform admin',
  'src/pages/admin/SuperAdminPortal.jsx': 'platform admin',
  'src/components/admin/ErrorDiagnosticsPanel.jsx': 'support: error log status',
  'src/pages/BackupRestore.jsx': 'backup download / restore stay open',
  'src/pages/LabelPrinting.jsx': 'printing labels stays open',
  'src/pages/settings/ApiPanel.jsx': 'settings',
  'src/components/sales/EwayBillModal.jsx': 'paperwork on an existing invoice (server allows it)',
  'src/components/invoices/useInvoiceActions.js': 'delivery paperwork on an existing invoice (server allows it)',
};

const GATED = /\busePlanLock\b|\bLockable\b/;

const callsOf = (src) => ENTRY_WRITES.filter((n) => new RegExp(`(^|[^.\\w])${n}\\s*\\(`).test(src));
const DIRECT = /\.from\(\s*['"`][a-z_]+['"`]\s*\)[\s\S]{0,200}?\.(insert|update|upsert|delete)\(|supabase\.rpc\(\s*['"`](?!get_|list_|search_|read_|find_|count_|report_|gl_|gstr|trial_|balance_|ar_|ap_|pl_)/;

describe('plan lock: every write a screen can start is gated or open by design', () => {
  const rows = UI.map((f) => {
    const src = fs.readFileSync(path.join(ROOT, f), 'utf8');
    return { f, calls: callsOf(src), direct: DIRECT.test(src), gated: GATED.test(src) };
  }).filter((r) => r.calls.length || r.direct);

  it('found the write call sites (sanity)', () => {
    expect(rows.length).toBeGreaterThan(30);
  });

  it('no ungated write outside the OPEN list', () => {
    const bad = rows.filter((r) => !r.gated && !OPEN[r.f]).map((r) => `${r.f}: ${r.direct ? 'direct write ' : ''}${r.calls.join(', ')}`);
    expect(bad).toEqual([]);
  });

  it('the OPEN list has no stale entries', () => {
    const stale = Object.keys(OPEN).filter((f) => !rows.some((r) => r.f === f));
    expect(stale).toEqual([]);
  });
});
