import React, { act } from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom';

/**
 * Every CSV export. "ordinary" holds the whole file as it was written before
 * words became text: with no sign at the start and no quote in a name, not a
 * byte differs. The other tests hold what changed. Names and figures made up.
 */
const db = vi.hoisted(() => ({ rows: {}, onExport: null, onProductExport: null, gstr1: null, invoices: [], files: [] }));
vi.mock('../components/reports/useReportData', () => ({ default: ({ table }) => {
  if (!db.rows[table]) db.rows[table] = [];
  return { data: db.rows[table], loading: false, error: null, refetch() {} };
} }));
vi.mock('../components/reports/ReportHeader', () => ({ default: (p) => { db.onExport = p.onExport; return null; } }));
vi.mock('../components/reports/frame', async (real) => ({
  ...(await real()),
  ReportButton: ({ onClick, children }) => { if (children === 'Export') db.onProductExport = onClick; return <button type="button" onClick={onClick}>{children}</button>; },
}));
vi.mock('../components/reports/PLTieOut', () => ({ default: () => null }));
vi.mock('../components/reports/usePLRanged', () => ({ default: () => ({ pl: null, loading: false, error: null, refetch() {} }) }));
vi.mock('../components/reports/PremiumReportView', () => ({ default: () => null }));
vi.mock('../components/reports/ReportPeriodBar', () => ({ default: () => null, useReportPeriod: () => ({ range: { from: '2026-12-01', to: '2026-12-31' } }) }));
vi.mock('../components/reports/useGstr3bOutward', () => ({ useGstr1Outward: () => ({ gstr1: {}, loading: false, error: null, refetch() {} }) }));
vi.mock('../components/reports/gstr1Figures', () => ({ gstr1Totals: () => ({}) }));
vi.mock('../utils/gstReporting', () => ({ gstr1FromServer: () => db.gstr1, downloadGSTR1JSON() {}, downloadGSTR1Excel() {}, shareGSTWithCA() {}, rateLabel: (v) => v }));
vi.mock('../lib/rustcore/gstShadow', () => ({ shadowGstr1() {} }));
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({}), rpc: () => Promise.resolve({ data: [], error: null }) } }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { name: 'Test Shop' }, currentTenant: { plan: 'PRO' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => ({ clients: [] }) }));
vi.mock('../hooks/useSales', () => ({ useSales: () => ({ invoices: db.invoices, recordInvoicePayment() {}, enqueueIrn() {}, refetch() {} }) }));
vi.mock('../hooks/useEstimates', () => ({ useEstimates: () => ({ estimates: [] }) }));

globalThis.React = React;
const { todayISOInAppTZ } = await import('./utils');
const { buildCSV } = await import('./reportExport');
const { downloadCSV } = await import('../utils/csvExport');
const { csvRows, toCsv } = await import('./expenseList');

const TODAY = todayISOInAppTZ();
const NAME = 'Plain Stores';
const BAD = '=HYPERLINK("x")';

function stubFiles() {
  db.files.length = 0;
  vi.stubGlobal('Blob', class { constructor(parts) { db.files.push(parts.join('')); } });
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:x');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
}
let done;
beforeEach(() => { db.rows = {}; db.invoices = []; db.onExport = null; db.onProductExport = null; stubFiles(); });
afterEach(async () => { await done?.(); done = null; vi.restoreAllMocks(); vi.unstubAllGlobals(); });

/** A report drawn once; its Export is then asked for. */
async function exported(path, rows, which = 'onExport') {
  db.rows = rows;
  const { default: Report } = await path();
  renderToStaticMarkup(<MemoryRouter><Report /></MemoryRouter>);
  vi.stubGlobal('document', { createElement: () => ({ click() {}, setAttribute() {}, style: {} }), body: { appendChild() {}, removeChild() {} } });
  db[which]();
  return db.files.at(-1);
}

const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];
/** Drawn on a small DOM, the named buttons pressed one after another. */
async function pressed(element, ...words) {
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const root = createRoot(container);
  await act(async () => root.render(<MemoryRouter>{element}</MemoryRouter>));
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  for (const word of words) {
    const button = all(container).find((n) => n.nodeName.toLowerCase() === 'button' && n.textContent.includes(word));
    await act(async () => props(button).onClick({ stopPropagation() {}, preventDefault() {} }));
  }
  return db.files.at(-1);
}

describe('the report frames (lib/reportExport)', () => {
  const columns = [{ key: 'name', label: 'Name' }, { key: 'amount', label: 'Amount', type: 'currency' }, { key: 'change', label: 'Change' }];
  it('ordinary', () => {
    expect(buildCSV({ columns, data: [{ name: NAME, amount: -50, change: '-12.5' }], totals: { amount: -50 } }))
      .toBe('Name,Amount,Change\nPlain Stores,-50,-12.5\nTOTAL,-50,\n');
  });
  it('words are text; a money column and a figure below zero are not touched', () => {
    expect(buildCSV({ columns, data: [{ name: BAD, amount: '-50.00', change: '@x' }], totals: { change: '+y' } }))
      .toBe('Name,Amount,Change\n"\'=HYPERLINK(""x"")",-50.00,\'@x\nTOTAL,,\'+y\n');
  });
});

describe('the data exports (utils/csvExport)', () => {
  const file = (data, shop) => {
    vi.stubGlobal('alert', () => {});
    vi.stubGlobal('document', { createElement: () => ({ click() {}, setAttribute() {}, style: {} }), body: { appendChild() {}, removeChild() {} } });
    vi.spyOn(Date.prototype, 'toLocaleString').mockReturnValue('then');
    downloadCSV(data, 'x', shop);
    return db.files.at(-1);
  };
  it('ordinary', () => {
    expect(file([{ name: NAME, qty: -2, margin: '-12.5', gone: null }], 'Test Shop'))
      .toBe('"Test Shop - Data Export"\n"Generated on: then"\n\n"NAME","QTY","MARGIN","GONE"\n"Plain Stores","-2","-12.5",""');
  });
  it('words are text, and the shop name too', () => {
    expect(file([{ name: BAD, sku: '-A1' }], '=Shop "A"'))
      .toBe('"\'=Shop ""A"" - Data Export"\n"Generated on: then"\n\n"NAME","SKU"\n"\'=HYPERLINK(""x"")","\'-A1"');
  });
});

describe('All transactions', () => {
  const report = () => import('../components/reports/AllTransactionsReport');
  const rows = (party) => ({ purchases: [{ id: 'abc', date: '2026-12-02', total_amount: -5, supplier_name: party }] });
  const head = '"Date","Type","Party / Description","Direction","Amount","Reference"\n"2026-12-02","Purchase",';
  it('ordinary', async () => {
    expect(await exported(report, rows(NAME))).toBe(`${head}"Plain Stores","Money Out","-5.00","PUR-ABC"`);
  });
  it('a sign and a quote', async () => {
    expect(await exported(report, rows(BAD))).toBe(`${head}"'=HYPERLINK(""x"")","Money Out","-5.00","PUR-ABC"`);
  });
});

const bill = (name, over) => ({ id: 'sal-1', date: '2026-12-02', totalAmount: 100, totalCogs: 150, customerInfo: { name }, items: [], paymentMethod: 'CASH', paymentStatus: 'PAID', ...over });

describe('Bill-wise profit', () => {
  const report = () => import('../components/reports/BillWiseProfitReport');
  const head = '"Date","Reference","Customer","Revenue","Cost","Profit","Margin %"\n"2026-12-02","SAL-1",';
  it('ordinary', async () => {
    expect(await exported(report, { sales: [bill(NAME)] })).toBe(`${head}"Plain Stores","100.00","150.00","-50.00","-50.0%"`);
  });
  it('a sign and a quote', async () => {
    expect(await exported(report, { sales: [bill(BAD)] })).toBe(`${head}"'=HYPERLINK(""x"")","100.00","150.00","-50.00","-50.0%"`);
  });
});

describe('Business (sales)', () => {
  const report = () => import('../components/reports/BusinessReport');
  const head = '"Date","Invoice","Customer","Amount","Payment","Status"\n"2026-12-02","SAL-1",';
  it('ordinary', async () => {
    expect(await exported(report, { sales: [bill(NAME)] })).toBe(`${head}"Plain Stores","100","CASH","PAID"`);
  });
  it('a sign and a quote', async () => {
    expect(await exported(report, { sales: [bill(BAD)] })).toBe(`${head}"'=HYPERLINK(""x"")","100","CASH","PAID"`);
  });
});

describe('Category profit', () => {
  const report = () => import('../components/reports/CategoryProfitReport');
  const rows = (category) => ({ sales: [bill(NAME, { items: [{ category, quantity: 2, rate: 50, costPrice: 75 }] })] });
  const head = '"Category","Units Sold","Revenue","Cost","Profit","Margin %","Share %"\n';
  const figures = '"2","100.00","150.00","-50.00","-50.00","100.00"';
  it('ordinary', async () => {
    expect(await exported(report, rows('Grain'))).toBe(`${head}"Grain",${figures}`);
  });
  it('a sign and a quote', async () => {
    expect(await exported(report, rows('+5" pipes'))).toBe(`${head}"'+5"" pipes",${figures}`);
  });
});

describe('Party profit', () => {
  const report = () => import('../components/reports/PartyProfitReport');
  const head = '"Customer","Revenue","Cost","Profit","Margin %","Orders"\n';
  const figures = '"100.00","150.00","-50.00","-50.00","1"';
  it('ordinary', async () => {
    expect(await exported(report, { sales: [bill(NAME)] })).toBe(`${head}"Plain Stores",${figures}`);
  });
  it('a sign and a quote', async () => {
    expect(await exported(report, { sales: [bill(BAD)] })).toBe(`${head}"'=HYPERLINK(""x"")",${figures}`);
  });
});

describe('Sale and purchase by party', () => {
  const report = () => import('../components/reports/SalePurchaseByPartyReport');
  const rows = (name) => ({ sales: [bill(name)], purchases: [{ id: 'p', total_amount: 40, supplier_name: 'Mill' }] });
  const file = (cell) => `"SALES BY CUSTOMER"\n"Customer","Orders","Amount"\n${cell},"1","100.00"\n\n"PURCHASES BY SUPPLIER"\n"Supplier","Orders","Amount"\n"Mill","1","40.00"`;
  it('each row is a row of its own, under its heading', async () => {
    expect(await exported(report, rows(NAME))).toBe(file('"Plain Stores"'));
  });
  it('a sign and a quote', async () => {
    expect(await exported(report, rows(BAD))).toBe(file('"\'=HYPERLINK(""x"")"'));
  });
});

describe('Product movement', () => {
  const report = () => import('../components/reports/ProductMovementReport');
  const rows = (name) => ({ products: [{ id: 'a', name, sku: 'S1', category: 'Grain', stock: -1, costPrice: 10 }], sales: [bill(NAME, { items: [{ id: 'a', quantity: 2, rate: 50 }] })] });
  const head = 'segment,product,sku,category,units_sold,revenue,sales_count,last_sold,stock_on_hand,units_per_day,days_of_cover,stock_value\n';
  const figures = 'S1,Grain,2,100.00,1,2026-12-02,-1,0.07,-15,-10.00';
  it('ordinary', async () => {
    expect(await exported(report, rows('Rice'), 'onProductExport')).toBe(`${head}FAST,Rice,${figures}`);
  });
  it('a sign', async () => {
    expect(await exported(report, rows('@rice'), 'onProductExport')).toBe(`${head}FAST,'@rice,${figures}`);
  });
});

describe('Product sales', () => {
  const file = async (client) => {
    db.rows = { products: [{ id: 'a', name: 'Rice' }], sales: [bill(client, { items: [{ id: 'a', quantity: 2, rate: 50 }] })] };
    const { default: Report } = await import('../components/reports/ProductSalesReport');
    db.onExport = null;
    await pressed(<Report />, 'Rice');
    db.onExport();
    return db.files.at(-1);
  };
  const head = '"Date","Sale Ref","Client","Quantity","Rate","Total"\n"2026-12-02","sal-1",';
  it('ordinary', async () => { expect(await file(NAME)).toBe(`${head}"Plain Stores","2","50","100"`); });
  it('a sign', async () => { expect(await file(BAD)).toBe(`${head}"'=HYPERLINK(""x"")","2","50","100"`); });
});

describe('GSTR-1, the portal file: only the quote mark changes', () => {
  const file = async (name) => {
    db.gstr1 = { totals: { invoiceCount: 1 }, notRecorded: { bills: 0, invoicesWithoutRate: 0 }, b2b: [{ receiver: name, value: -5, note: null }], b2cl: [], b2cs: [], hsn: [], docs: [] };
    const { default: Report } = await import('../components/reports/GSTR1Report');
    return pressed(<Report />, 'Export', 'B2B');
  };
  it('ordinary', async () => { expect(await file('A \\ B\nStores')).toBe('receiver,value,note\n"A \\\\ B\\nStores",-5,""'); });
  it('a sign stays; a quote is doubled, also after a backslash', async () => {
    expect(await file('=5" \\" x')).toBe('receiver,value,note\n"=5"" \\\\"" x",-5,""');
  });
});

describe('Client payments', () => {
  const file = async (name, notes) => {
    const { default: List } = await import('../components/clients/ClientPayments');
    return pressed(<List clientPayments={[{ id: 'p', client_id: 'c', date: '2026-12-02', payment_method: 'CASH', amount: -5, notes }]} clients={[{ id: 'c', name }]} businessProfile={{}} />, 'EXPORT CSV');
  };
  const head = '"Date","Client","Method","Amount","Notes","Recorded At"\n"2026-12-02",';
  it('ordinary', async () => { expect(await file(NAME, 'old "due"')).toBe(`${head}"Plain Stores","Cash","-5","old ""due""",""`); });
  it('a sign', async () => { expect(await file('@Stores', '-paid')).toBe(`${head}"'@Stores","Cash","-5","'-paid",""`); });
});

describe('Expenses', () => {
  const file = (note) => toCsv(csvRows([{ date: '2026-12-02', note, category: 'Rent', payment_method: 'UPI', amount: -5 }]));
  const head = 'Date,Description,Category,PaidVia,Amount,GST_Rate,ITC_Amount,Vendor_GSTIN\n2026-12-02,';
  it('ordinary', () => { expect(file('a, b')).toBe(`${head}"a, b",Rent,UPI,-5,,0,`); });
  it('a sign', () => { expect(file('=1+1')).toBe(`${head}'=1+1,Rent,UPI,-5,,0,`); });
});

describe('Invoices', () => {
  const file = async (client) => {
    db.invoices = [{ id: 'i', invoice_number: 'INV-1', client_name: client, grand_total: 100, paid_amount: 100, payment_status: 'PAID', invoice_date: TODAY }];
    const { default: Page } = await import('../pages/Invoices');
    return pressed(<Page />, 'Export');
  };
  it('ordinary', async () => {
    expect(await file(NAME)).toBe(`date,invoice,client,taxable,grand_total,paid_amount,outstanding,status\n${TODAY},INV-1,Plain Stores,,100,100,0,PAID`);
  });
  it('a sign', async () => { expect(await file('+Stores')).toContain(`,INV-1,'+Stores,`); });
});

describe('Sales list', () => {
  const file = async (name) => {
    const { default: List } = await import('../pages/sales/components/InvoiceList');
    return pressed(<List sales={[{ id: 'SAL-1', date: TODAY, shopId: 'c', totalAmount: 100, paidAmount: 100, discount: -1, paymentStatus: 'PAID', paymentMethod: 'CASH', items: [] }]} clients={[{ id: 'c', name }]} />, 'Export');
  };
  const head = 'date,time,invoice,client,cashier,items,subtotal,tax,discount,total,paid,amount_received,outstanding,status,payment_method\n';
  it('ordinary', async () => {
    expect((await file(NAME)).replace(new RegExp(`^(${TODAY}),[^,]*,`, 'm'), '$1,TIME,')).toMatch(new RegExp(`^${head}${TODAY},TIME,[^,]*,Plain Stores,,0,,,-1,100,100,,0,PAID,CASH$`));
  });
  it('a sign', async () => { expect(await file('@Stores')).toContain(`,'@Stores,`); });
});

describe('dashes and telephone numbers are left as they are', () => {
  const PHONE = '+91 (484) 123-4567';
  const frame = (key, label, value) => buildCSV({ columns: [{ key, label }], data: [{ [key]: value }] });
  it.each([
    ['GSTR-1 HSN summary tab', 'hsn', 'HSN / SAC', '---'],
    ['Expenses report', 'note', 'Note', '-'],
    ['Staff list', 'department', 'Department', '-'],
    ['Fast and slow movers', 'sku', 'SKU', '-'],
    ['Clients', 'phone', 'Phone', PHONE],
    ['Supplier aging', 'phone', 'Phone', '+914841234567'],
    ['Customer aging', 'phone', 'Phone', '+91 98'],
  ])('report frame, %s', (_report, key, label, value) => {
    expect(frame(key, label, value)).toBe(`${label}\n${value}\n`);
  });
  it('Expenses page', () => {
    expect(toCsv(csvRows([{ date: '2026-12-02', note: '-', category: PHONE, amount: 5 }]))).toContain(`2026-12-02,-,${PHONE},CASH,5,`);
  });
  it('All transactions', async () => {
    expect(await exported(() => import('../components/reports/AllTransactionsReport'), { purchases: [{ id: 'abc', date: '2026-12-02', total_amount: 5, supplier_name: '-' }] }))
      .toContain('"Purchase","-","Money Out"');
  });
  it('a sign with anything else after it is still text', () => {
    for (const v of ['-A1', '- -', '+91+2', '+SUM(A1)', '+91 ext 4', '+', '-=1']) expect(frame('name', 'Name', v)).toBe(`Name\n'${v}\n`);
  });
});

describe('GSTR-1 section files: a list in a cell stays in its cell', () => {
  it('B2B rates are quoted with their quotes doubled', async () => {
    db.gstr1 = { totals: { invoiceCount: 1 }, notRecorded: { bills: 0, invoicesWithoutRate: 0 }, b2b: [{ invoiceNo: 'A1', rates: [{ taxRate: 5, note: 'a "b"' }, { taxRate: 18 }], igst: -1 }], b2cl: [], b2cs: [], hsn: [], docs: [] };
    const { default: Report } = await import('../components/reports/GSTR1Report');
    expect(await pressed(<Report />, 'Export', 'B2B'))
      .toBe('invoiceNo,rates,igst\n"A1","[{""taxRate"":5,""note"":""a \\""b\\""""},{""taxRate"":18}]",-1');
  });
});
