import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

/**
 * Plan-ended lock (20270210): every write the web can start, CALL BY CALL,
 * is either GATED where it is made or on the OPEN list with the reason it
 * stays open while the plan has ended.
 *
 * What the server does with a web write while the shop is locked: the web
 * sends no live header, so the server ACCEPTS the write and flags it for the
 * owner (plan_limit_overages); it does not refuse it. (Only a live phone bill,
 * a till bill sent online, an appointment completion, Invoice only, a
 * signed-in invoice POST, and adding a login are refused.) So on the web the
 * gate on the screen is what stops a new entry; this test keeps that gate in
 * place for every call.
 *
 * A write site is:
 *   - a direct table write to a plan-locked table (the ENTRY and DERIVED list
 *     read from 20270210): <any client>.from('t')...insert/update/upsert/
 *     delete, or restInsert / restUpdate / restUpsert / restDelete('t');
 *   - an RPC that is not a read: <any client>.rpc('name');
 *   - in a screen, a call of a WRITER (a hook or lib function that contains a
 *     write site, plus the named entry writes below).
 *
 * In hooks, contexts and lib files (src/hooks, src/context, src/lib, and
 * src/pages/<x>/lib) the function holding a write site becomes a WRITER, so
 * the screens that call it are checked instead, unless that function is on
 * the OPEN list.
 *
 * In screens (src/pages, src/components) each write site or WRITER call must
 * be gated in the function that makes it: a plan check before it
 * (blocked() / planBlocked() / isPlanLocked...), or the function is wrapped
 * by guard(...) / guardPlan(...) or sits on a <Lockable> button. Otherwise it
 * must be on the OPEN list, by file and function.
 */

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const walk = (d) => fs.readdirSync(d, { withFileTypes: true })
  .flatMap((e) => (e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]));
const FILES = ['src/pages', 'src/components', 'src/hooks', 'src/lib', 'src/context']
  .flatMap((d) => walk(path.join(ROOT, d)))
  .filter((f) => /\.(js|jsx)$/.test(f) && !/\.test\.|[\\/]dev[\\/]/.test(f))
  .map((f) => path.relative(ROOT, f).split(path.sep).join('/'));
const isLibLike = (f) => /^src\/(hooks|context|lib)\//.test(f) || /^src\/pages\/[^/]+\/lib\//.test(f);

/** The guarded tables, read from the migration so the two cannot drift. */
const MIGRATION = fs.readFileSync(path.join(ROOT, 'supabase/migrations/20270210_plan_ended_lock.sql'), 'utf8');
const TABLES = (() => {
  const start = MIGRATION.indexOf("-- ENTRY\n    'sales'");
  const block = MIGRATION.slice(start, MIGRATION.indexOf(']\n  LOOP', start));
  return new Set([...block.matchAll(/'([a-z_]+)'/g)].map((m) => m[1]));
})();

/**
 * WRITERS: hook and lib functions that make an entry. A screen calling one is
 * checked like a write. Plain names are matched in every screen; a name
 * qualified by its hook ('useEstimates.create') only in screens that use that
 * hook (short names like create / update / remove are common).
 * Every write site in a hook or lib function must belong to a WRITER here or
 * be on the OPEN list: nothing is classified by guesswork.
 */
const WRITERS = [
  'processSalesReturn', 'createOrder', 'updateOrder', 'advanceStatus', 'deleteOrder', 'createTicket',
  'openTab', 'saveTab', 'settleTab', 'transferTab', 'mergeTabs', 'recordVanSale',
  'addExpense', 'updateExpense', 'deleteExpense', 'addRecurringTemplate', 'setRecurringActive',
  'deleteRecurringTemplate', 'adjustStock', 'addProduct', 'updateProduct', 'addProductWithOpeningStock', 'deleteProduct', 'loadVan', 'unloadVan',
  'addClient', 'updateClient', 'deleteClient', 'addSupplier', 'updateSupplier', 'deleteSupplier',
  'addEmployee', 'updateEmployee', 'deleteEmployee', 'deletePayrollRecord', 'processPayroll', 'addUser', 'deleteUser',
  'createBom', 'deleteBom', 'createProductionOrder', 'completeOrder', 'setProducedQty', 'setPlannedQty',
  'dispatchRoute', 'updateDayBook', 'addTxn', 'transfer', 'addTable', 'voidTab', 'transferStock',
  'deductRecipeIngredients', 'setSupplierGstin', 'settlePayment',
  'useAppointments.book', 'useAppointments.update', 'useAppointments.setStatus', 'useAppointments.remove',
  'useEstimates.create', 'useEstimates.update', 'useEstimates.setStatus', 'useEstimates.remove',
  'useInventory.add', 'useInventory.addWithOpeningStock', 'useInventory.remove',
  'usePurchases.update', 'usePurchases.updateStatus', 'usePurchases.remove',
  'useSales.update', 'useSales.placeSale', 'useSales.editSale', 'useSales.dispatchSale', 'useSales.deleteSale',
  'useSales.convertSaleToInvoice', 'useSales.createInvoice', 'useSales.reverseSalesReturn',
  'usePurchases.add', 'useInventory.update', 'useManufacturing.deleteOrder',
  'markAttendance', 'saveAttendanceBatch', 'updateUser', 'updateProductRow', 'resetEmployeesDailyData',
];
const writerName = (w) => w.split('.').pop();

/** RPC names that only read. */
const READ_RPC = /^(get_|list_|search_|read_|find_|count_|report_|gl_|gstr|trial_|balance_|ar_|ap_|pl_|my_|till_exceptions_list|phone_sync_probe|backup_status|drive_backup_status|shop_backup_manifest|export_shop_table|payroll_grandfathered)/;

/**
 * Open while the plan has ended, by 'file#function' (or 'file' for every
 * site in it). Settlement of things already taken stays open; new business
 * does not (Director, 17 Dec 2026).
 */
const OPEN = {
  // not a shop entry
  'src/pages/BackupRestore.jsx': 'backup download / restore stay open',
  'src/lib/backupStatus.js': 'records that a backup was taken',
  'src/lib/auditLog.js': 'audit trail',
  'src/lib/errorLogger.js': 'error report',
  'src/lib/askClient.js': 'Ask settings',
  'src/lib/shopTextStyle.js': 'shop setting',
  'src/lib/razorpayCheckout.js': 'paying for a plan',
  'src/context/TenantContext.jsx': 'shop settings (address)',
  'src/context/AuthContext.jsx': 'a platform admin row at sign-in, not a shop entry',
  'src/pages/LabelPrinting.jsx': 'printing labels: saves a missing barcode on an existing product',
  'src/hooks/useSales.js#updateInvoiceDelivery': 'delivery details of an existing invoice (server: paperwork)',
  'src/pages/sales/index.jsx#addSale': 'recipe stock after a sale the screen already let through (sale path frozen)',
  // paperwork on something that already exists (server: paperwork, not an entry)
  'src/components/sales/EwayBillModal.jsx': 'e-way bill of an existing invoice (server: paperwork)',
  'src/components/invoices/useInvoiceActions.js': 'delivery paperwork on an existing invoice (server: paperwork)',
  'src/pages/Orders.jsx#toggleDelivery': 'delivery details of an existing invoice (server: paperwork)',
  // collecting and paying what is owed (server: open RPCs)
  'src/hooks/usePeople.js#editClientPayment': 'client receipt (server: open RPC)',
  'src/hooks/usePeople.js#deleteClientPayment': 'client receipt (server: open RPC)',
  'src/hooks/usePurchases.js#deleteSupplierPayment': 'supplier payment (server: open RPC)',
  'src/lib/editSupplierPayment.js': 'supplier payment (server: open RPC)',
  'src/hooks/useAccounts.js#payEMI': 'loan EMI: paying what is owed, like a supplier payment (server: open, 20270217)',
  // settlement of things already taken (Director, 17 Dec 2026)
  'src/hooks/useKOT.js#updateStatus': 'kitchen status of an existing ticket (server: paperwork, 20270217)',
  'src/hooks/useTillBills.js#resolveTillBill': 'till review note (server: till intake record, not guarded)',
  'src/hooks/useOperations.js#updateStopStatus': "driver's stop outcome of an existing route (server: paperwork, 20270217)",
  'src/hooks/useOperations.js#reconcileRoute': 'end trip: returns unsold stock (server: open RPC, 20270217)',
  'src/hooks/useOperations.js#markFailedDelivery': 'failed delivery of an existing invoice (server: paperwork)',
  'src/hooks/useOperations.js#markDeliveredWithProof': 'delivered with proof on an existing invoice (server: paperwork)',
  // logins: switching off, removing and editing stay open (the server refuses
  // only a change that takes a seat; the screen gates Add and switch-on)
  'src/pages/Users.jsx#runConfirm': 'switching a login off / removing it frees a seat (server allows it)',
  'src/pages/Users.jsx#setStatus': 'switch off is open; switch on is gated in activate() before it gets here',
  'src/pages/Users.jsx#handleSubmit': 'editing a login (name, roles); Add login is gated before addUser',
  // floor plan: restaurant_tables is SETUP on the server, not plan-locked
  'src/pages/sales/components/FloorPlan.jsx#addShape': 'adds a table to the floor plan (restaurant_tables: setup, not locked)',
  'src/pages/sales/components/TablesFloor.jsx#submitAdd': 'adds a table to the floor plan (restaurant_tables: setup, not locked)',
};

const SITE_PATTERNS = [
  { re: /\b(\w+)\s*\.from\(\s*['"`](\w+)['"`]\s*\)([\s\S]{0,300}?)\.(insert|update|upsert|delete)\(/g, keep: (m) => TABLES.has(m[2]) && !/\.from\(|\bselect\([^)]*\)\s*;/.test(m[3]), what: (m) => `${m[4]} ${m[2]}` },
  { re: /\brest(Insert|Update|Upsert|Delete)\(\s*['"`](\w+)['"`]/g, keep: (m) => TABLES.has(m[2]), what: (m) => `rest${m[1]} ${m[2]}` },
  { re: /\b(\w+)\s*\.rpc\(\s*['"`](\w+)['"`]/g, keep: (m) => !READ_RPC.test(m[2]), what: (m) => `rpc ${m[2]}` },
];

const lineOf = (src, idx) => src.slice(0, idx).split('\n').length;
// a line that OPENS a function body (a one-line arrow that closes on the same
// line does not count)
const FN_START = /(=>\s*[{(]?|\bfunction\b.*\{|^\s*on[A-Z]\w*=\{\s*(async\s*)?\(?[^)]*\)?\s*=>\s*\{?)\s*$/;
const nameOf = (line) => (line.match(/(?:const|let|var)\s+(\w+)\s*=/) || line.match(/function\s+(\w+)/)
  || line.match(/^\s*(on[A-Z]\w*)=\{/) || line.match(/^\s*(\w+)\s*:\s*(?:async\s*)?(?:\(|\w+\s*=>)/) || line.match(/^\s*(\w+)\s*\(.*\)\s*\{\s*$/) || [])[1] || null;

/** The function around a line: its first line number and name (null at top level). */
const strip = (l) => l.replace(/(['"`])(?:\\.|(?!\1).)*\1/g, '').replace(/\/\/.*$/, '');
const count = (l, ch) => (strip(l).split(ch).length - 1);
function enclosing(lines, lineNo) {
  const own = lines[lineNo - 1].match(/^\s*(?:const|let)\s+(\w+)\s*=\s*(?:async\s*)?(?:\([^)]*\)|\w+)\s*=>/);
  if (own) return { start: lineNo, name: own[1] };
  let pending = 0; // closing braces seen below that a line above must match first
  for (let i = lineNo - 1; i >= 1; i -= 1) {
    const l = lines[i - 1];
    const o = count(l, '{'); const c = count(l, '}');
    pending += c;
    if (o > pending) { // this line opens a block the site is inside
      if (FN_START.test(l)) {
        const name = nameOf(l);
        if (name) return { start: i, name };
      }
      pending = 0;
    } else {
      pending -= o;
    }
  }
  return { start: 1, name: null };
}

const GATE_CALL = /\b\w*(?:[bB]locked|isPlanLocked)\w*\s*\(|\bif\s*\(\s*(?:plan)?[lL]ocked\b|\bplanLocked\s*\?|\bisPlanLockedOrPoster\b/;
function gated(src, lines, site) {
  const { start, name } = enclosing(lines, site.line);
  if (GATE_CALL.test(lines.slice(start - 1, site.line).join('\n'))) return true;
  if (!name) return false;
  const n = name.replace(/[$]/g, '\\$&');
  if (new RegExp(`\\bguard\\w*\\(\\s*(async\\s*)?\\(?[^)]*\\)?\\s*(=>[\\s\\S]{0,200}?)?\\b${n}\\b`).test(src)) return true;
  if (new RegExp(`\\b\\w*[gG]uard\\w*\\(\\s*${n}\\b`).test(src)) return true;
  return new RegExp(`<Lockable[^>]*>[\\s\\S]{0,400}?\\b${n}\\b`).test(src);
}

function scan() {
  const sites = [];
  const read = (f) => fs.readFileSync(path.join(ROOT, f), 'utf8');
  for (const f of FILES) {
    const src = read(f);
    const lines = src.split('\n');
    for (const p of SITE_PATTERNS) {
      for (const m of src.matchAll(p.re)) {
        if (!p.keep(m)) continue;
        const line = lineOf(src, m.index);
        if (/^\s*(\/\/|\*|\/\*)/.test(lines[line - 1])) continue; // a comment
        sites.push({ f, line, fn: enclosing(lines, line).name, what: p.what(m), lib: isLibLike(f) });
      }
    }
  }
  // screen calls of writers
  for (const f of FILES) {
    if (isLibLike(f)) continue;
    const src = read(f);
    const lines = src.split('\n');
    for (const w of WRITERS) {
      const hook = w.includes('.') ? w.split('.')[0] : null;
      const n = writerName(w);
      let names = [n];
      let objs = [];
      if (hook) {
        if (!new RegExp(`\\b${hook}\\b`).test(src)) continue;
        // const { a, n: alias } = useHook(...)  /  const obj = useHook(...)
        names = [];
        for (const d of src.matchAll(new RegExp(`(?:const|let)\\s*\\{([^}]*)\\}\\s*=\\s*${hook}\\(`, 'g'))) {
          for (const part of d[1].split(',')) {
            const [k, alias] = part.split(':').map((x) => x.trim().replace(/\s*=.*$/, ''));
            if (k === n) names.push(alias || k);
          }
        }
        objs = [...src.matchAll(new RegExp(`(?:const|let)\\s+(\\w+)\\s*=\\s*${hook}\\(`, 'g'))].map((x) => x[1]);
      }
      const forms = [
        ...names.map((x) => new RegExp(`(^|[^.\\w])${x}\\s*\\(`, 'g')),
        ...objs.map((o) => new RegExp(`(^|[^.\\w])${o}\\.${n}\\s*\\(`, 'g')),
      ];
      for (const re of forms) {
        for (const m of src.matchAll(re)) {
          const line = lineOf(src, m.index + m[1].length);
          const l = lines[line - 1];
          if (new RegExp(`(function\\s+${n}\\b|\\b${n}\\s*=\\s*(async|\\())`).test(l)) continue; // its own definition
          if (/^\s*(\/\/|\*)/.test(l)) continue;
          if (sites.some((x) => x.f === f && x.line === line && x.what === `calls ${n}`)) continue;
          sites.push({ f, line, fn: enclosing(lines, line).name, what: `calls ${n}`, lib: false });
        }
      }
    }
  }
  return { sites, writers: WRITERS };
}

const { sites, writers } = scan();
const screenSites = sites.filter((s) => !s.lib);
const openFor = (s) => OPEN[s.f] || (s.fn && OPEN[`${s.f}#${s.fn}`]);

describe('plan lock: every write the web can start is gated where it is made, or open by design', () => {
  it('found the write sites (sanity)', () => {
    expect(TABLES.size).toBeGreaterThan(50);
    expect(TABLES.has('kot_tickets') && TABLES.has('route_stops')).toBe(true);
    expect(screenSites.length).toBeGreaterThan(60);
    expect(sites.filter((s) => s.lib).length).toBeGreaterThan(60);
  });

  it('every write in a hook or lib function belongs to a WRITER or is open (explicit list)', () => {
    const names = new Set(writers.map(writerName));
    const bad = sites
      .filter((s) => s.lib && !openFor(s) && !(s.fn && names.has(s.fn)))
      .map((s) => `${s.f}:${s.line} ${s.fn || '(top level)'}: ${s.what}`);
    expect(bad).toEqual([]);
  });

  it('no ungated write call outside the OPEN list (checked per call, any client variable)', () => {
    const bad = screenSites
      .filter((s) => !openFor(s))
      .filter((s) => !gated(fs.readFileSync(path.join(ROOT, s.f), 'utf8'), fs.readFileSync(path.join(ROOT, s.f), 'utf8').split('\n'), s))
      .map((s) => `${s.f}:${s.line} ${s.fn || '(top level)'}: ${s.what}`);
    expect(bad).toEqual([]);
  });

  it('a second ungated write in a file that already uses the lock is caught', () => {
    const src = [
      "import { usePlanLock } from '../context/planLockState';",
      'export function Page() {',
      '  const { blocked } = usePlanLock();',
      '  const save = async () => {',
      '    if (blocked()) return;',
      '    await addClient({ name: 1 });',
      '  };',
      '  const sneak = async () => {',
      "    await db.from('clients').insert({ name: 2 });",
      '  };',
      '}',
    ].join('\n');
    const lines = src.split('\n');
    expect(gated(src, lines, { line: 6 })).toBe(true);
    expect(gated(src, lines, { line: 9 })).toBe(false);
    expect(enclosing(lines, 9).name).toBe('sneak');
  });

  it('the OPEN list has no stale entries', () => {
    const stale = Object.keys(OPEN).filter((k) => {
      const [f, fn] = k.split('#');
      return !sites.some((s) => s.f === f && (!fn || s.fn === fn));
    });
    expect(stale).toEqual([]);
  });
});
