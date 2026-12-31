import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * Till bills, web: the list in each state, the panel's two writes (success
 * and failure), the Sales banner, the menu row for a till shop and a shop
 * with no till, and who may see any of it. Invented names and figures only.
 */
const state = { user: { roles: ['OWNER'] }, answers: {}, tables: {}, calls: [] };

vi.mock('../../lib/supabase', () => {
  const from = (table) => {
    const q = { table, filters: [] };
    const chain = {
      select(cols, opts) { q.select = cols; q.opts = opts; return chain; },
      eq(c, v) { q.filters.push(['eq', c, v]); return chain; },
      in(c, v) { q.filters.push(['in', c, v]); return chain; },
      limit(n) { q.filters.push(['limit', n]); return chain; },
      then(res, rej) {
        state.calls.push({ from: table, ...q });
        return Promise.resolve(state.tables[table] || { data: [], error: null }).then(res, rej);
      },
    };
    return chain;
  };
  return {
    supabase: {
      rpc: async (fn, args, opts) => {
        state.calls.push({ rpc: fn, args, opts });
        const a = state.answers[fn];
        return typeof a === 'function' ? a(args) : (a || { data: null, error: null });
      },
      from,
    },
  };
});
vi.mock('../../context/AuthContext', () => ({
  useAuth: () => ({
    currentUser: state.user,
    hasPermission: (m, a) => {
      const r = state.user?.roles || [];
      if (r.includes('OWNER')) return true;
      if (r.includes('STAFF')) return a === 'view' || m === 'sales';
      return !!state.user?.permissions?.[m]?.[a];
    },
  }),
}));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', isModuleAllowed: () => true, isModuleOn: () => true, t: (k) => k }),
}));

globalThis.React = React;
const { renderToStaticMarkup } = await import('react-dom/server');
const { MemoryRouter } = await import('react-router-dom');
const { TillBillsView, default: TillBills } = await import('./TillBills.jsx');
const { default: TillBillPanel } = await import('./components/TillBillPanel.jsx');
const { TillRefusedBannerView } = await import('../../components/sales/TillRefusedBanner.jsx');
const { resetTillStores, useTillSummary } = await import('../../hooks/useTillBills');
const { buildNavGroups } = await import('../../components/shell/navGroups.jsx');
// The menu's own item builder, with the same navItem shape as useNavModel.
const buildNavGroupsForTest = ({ showTillBills }) => buildNavGroups({
  navItem: (label, path, _icon, _moduleKey, _verticalKey = null, extraHidden = false) => ({ label, path, hidden: extraHidden, locked: false }),
  t: (k) => k, isOwner: true, basePath: '', ICON: 18, showTillBills,
}).flatMap((g) => g.items);

const text = (h) => h.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const NOW = new Date('2026-12-13T08:00:00Z');

const refused = {
  id: '7f3a91c2-0000-4000-8000-000000000001', op: 'SALE', ref_id: 's1', sale_id: 's1', device_id: 'd1', bill_no: 'C1/26-27/1482',
  kind: 'REFUSED', code: 'NEGATIVE_STOCK_BLOCKED', status: 'OPEN', attempts: 2,
  message: 'NEGATIVE_STOCK_BLOCKED: Rice 5 kg has 0.00 in stock and this bill needs 1.00',
  first_at: '2026-12-13T06:00:00Z', last_at: '2026-12-13T07:40:00Z',
  payload: { billed_at: '2026-12-13T06:12:00Z', cashier_id: 'u1', lines: [{ product_id: 'P1', qty: 1, unit_price: 420, gst_rate: 5 }],
    payments: [{ method: 'CASH', amount: 441 }], cash_tendered: 500, client_total: 441 },
};
const flagged = {
  id: '2b9044de-0000-4000-8000-000000000002', op: 'SALE', ref_id: 's3', sale_id: 's3', device_id: 'd1', bill_no: 'C1/26-27/1479',
  kind: 'STOCK_BELOW_ZERO', code: 'STOCK_BELOW_ZERO', status: 'OPEN', attempts: 1,
  first_at: '2026-12-13T05:50:00Z', last_at: '2026-12-13T05:50:00Z',
  detail: { offline: true, lines: [{ product_id: 'P9', name: 'Oil 1 L', had: 4, sold: 6, short: 2 }] },
};
const dealt = { ...flagged, id: 'dd', status: 'RESOLVED', resolved_at: '2026-12-12T10:00:00Z', resolution_note: null };
const lookups = { users: { u1: 'Cashier A' }, products: { P1: 'Rice 5 kg' }, tillSales: { s3: { server_total: 2118.4, cashier_id: 'u1' } } };

const view = (props) => text(renderToStaticMarkup(
  <TillBillsView items={[]} counts={{ open: 0, refused: 0, flagged: 0, done: 0 }} lookups={{}} loading={false} error={null}
    filter="open" onFilter={() => {}} till="all" onTill={() => {}} now={NOW} onOpen={() => {}} onRetry={() => {}} {...props} />,
));

describe('the list, each state', () => {
  it('none: all clear, a green tick and a way to the dealt-with list', () => {
    const t = view({ counts: { open: 0, refused: 0, flagged: 0, done: 39 } });
    expect(t).toContain('All clear');
    expect(t).toContain('Nothing needs attention');
    expect(t).toContain('Every bill your tills have sent is in your books.');
    expect(t).toContain('See what was dealt with · 39');
    expect(t).not.toContain('Refused · not in your books');
  });

  it('waiting: the first read shows placeholder rows, not an empty page', () => {
    const t = view({ loading: true, counts: null });
    expect(t).toContain('Till bills');
    expect(t).not.toContain('Nothing needs attention');
  });

  it('refused and flagged: refused group first, plain reasons, amounts, waiting', () => {
    const h = renderToStaticMarkup(
      <TillBillsView items={[flagged, refused]} counts={{ open: 2, refused: 1, flagged: 1, done: 3 }} lookups={lookups}
        loading={false} error={null} filter="open" onFilter={() => {}} till="all" onTill={() => {}} now={NOW} onOpen={() => {}} onRetry={() => {}} />,
    );
    const t = text(h);
    expect(t).toContain('2 bills need a look');
    expect(t).toMatch(/All open\s*2\s*Refused\s*1\s*Flagged\s*1\s*Dealt with\s*3/);
    expect(t.indexOf('Refused · not in your books')).toBeLessThan(t.indexOf('Flagged · booked, worth a look'));
    expect(t).toContain('Rice 5 kg had no stock left');
    expect(t).toContain('Your shop stops sales below zero · sent 2 times');
    expect(t).toContain('₹441.00');
    expect(t).toContain('Today, 11:42 am');
    expect(t).toContain('Cashier A');
    expect(t).toContain('Sold more than the stock showed');
    expect(t).toContain('Oil 1 L: sold 6, books had 4');
    expect(t).toContain('₹2,118.40');
    expect(t).toMatch(/Refused.*Flagged/);
    expect(t).not.toContain('NEGATIVE_STOCK_BLOCKED:');    // never the raw message in the list
    expect(h).toContain('bg-bad-soft text-bad-text');      // red only on the refusal
  });

  it('refused filter: only refused rows; flagged filter: only flagged', () => {
    const base = { items: [flagged, refused], lookups, counts: { open: 2, refused: 1, flagged: 1, done: 0 } };
    const r = view({ ...base, filter: 'refused' });
    expect(r).toContain('Rice 5 kg had no stock left');
    expect(r).not.toContain('Sold more than the stock showed');
    const f = view({ ...base, filter: 'flagged' });
    expect(f).not.toContain('Rice 5 kg had no stock left');
    expect(f).toContain('Sold more than the stock showed');
    expect(view({ ...base, items: [flagged], filter: 'refused' })).toContain('No refused bills');
  });

  it('dealt with: the closed rows, how and when', () => {
    const t = view({ items: [dealt], filter: 'done', counts: { open: 0, refused: 0, flagged: 0, done: 1 }, lookups });
    expect(t).toContain('Seen');
    expect(t).toContain('12 Dec');
    expect(t).not.toContain('Flagged · booked, worth a look');
    expect(view({ filter: 'done' })).toContain('Nothing dealt with yet');
  });

  it('a failed read shows the server reason and a retry', () => {
    expect(view({ error: 'Access denied' })).toContain('Could not read till bills. The server said: Access denied');
  });
});

// ── interactive ──────────────────────────────────────────────────────────
let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const ev = { preventDefault() {}, stopPropagation() {} };
const button = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);
const click = async (el) => act(async () => { await props(el).onClick(ev); });
const mount = async (ui) => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(ui); });
};
const flush = async () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });

beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  state.calls = []; state.answers = {}; state.tables = {}; state.user = { roles: ['OWNER'] };
  resetTillStores();
});
afterEach(async () => {
  await act(async () => root?.unmount());
  root = null;
  dom.cleanup();
});

describe('the panel: set aside', () => {
  it('success: asks once, sends the optional note, hands back to the page', async () => {
    const onResolve = vi.fn(async () => ({ ok: true }));
    await mount(<TillBillPanel item={refused} lookups={lookups} now={NOW} onClose={() => {}} onResolve={onResolve} onAddStock={() => {}} />);
    expect(dom.document.body.textContent).toContain('Note for set aside (optional)');
    const ta = find((n) => n.nodeName === 'TEXTAREA');
    await act(async () => { props(ta).onChange({ target: { value: 'customer left' } }); });
    await click(button('Set aside'));
    expect(dom.document.body.textContent).toContain('This bill stays out of your books. The till keeps it in Waiting bills.');
    expect(onResolve).not.toHaveBeenCalled();
    const confirm = walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && n.textContent.trim() === 'Set aside').pop();
    await click(confirm);
    expect(onResolve).toHaveBeenCalledWith('customer left');
  });

  it('failure: the server reason is shown and the bill stays', async () => {
    const onResolve = vi.fn(async () => ({ ok: false, error: { code: 'P0002', message: 'TILL_EXCEPTION_UNKNOWN: no such till exception in this shop' } }));
    await mount(<TillBillPanel item={refused} lookups={lookups} now={NOW} onClose={() => {}} onResolve={onResolve} />);
    await click(button('Set aside'));
    const confirm = walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && n.textContent.trim() === 'Set aside').pop();
    await click(confirm);
    const t = dom.document.body.textContent;
    expect(t).toContain('The server said: TILL_EXCEPTION_UNKNOWN: no such till exception in this shop');
    expect(t).toContain('Bill C1/26-27/1482');
  });

  it('Add stock opens the purchase for the named product (no write here)', async () => {
    const onAddStock = vi.fn(); const onResolve = vi.fn();
    await mount(<TillBillPanel item={refused} lookups={lookups} now={NOW} onClose={() => {}} onResolve={onResolve} onAddStock={onAddStock} />);
    await click(button('Add stock'));
    expect(onAddStock).toHaveBeenCalledWith('P1');
    expect(onResolve).not.toHaveBeenCalled();
    const t = dom.document.body.textContent;
    expect(t).toContain('The customer paid ₹441.00 in cash; that money is not in your sales.');
    expect(t).toContain('NEGATIVE_STOCK_BLOCKED · ref 7f3a-91c2');
  });
});

describe('the panel: mark as seen', () => {
  it('success: one call, no note', async () => {
    const onResolve = vi.fn(async () => ({ ok: true }));
    await mount(<TillBillPanel item={flagged} lookups={lookups} now={NOW} onClose={() => {}} onResolve={onResolve} onCorrectStock={() => {}} />);
    expect(dom.document.body.textContent).toContain('This bill is in your books: ₹2,118.40. Nothing is missing.');
    expect(find((n) => n.nodeName === 'TEXTAREA')).toBeUndefined();
    await click(button('Mark as seen'));
    expect(onResolve).toHaveBeenCalledWith(null);
  });

  it('no answer: says it may have gone through, keeps the bill', async () => {
    const onResolve = vi.fn(async () => ({ ok: false, error: new TypeError('Failed to fetch') }));
    await mount(<TillBillPanel item={flagged} lookups={lookups} now={NOW} onClose={() => {}} onResolve={onResolve} />);
    await click(button('Mark as seen'));
    const t = dom.document.body.textContent;
    expect(t).toContain('No answer from the server. It may have gone through');
    expect(t).toContain('Bill C1/26-27/1479');
    expect(button('Mark as seen')).toBeTruthy();
  });

  it('a dealt-with row has no actions', async () => {
    await mount(<TillBillPanel item={dealt} lookups={lookups} now={NOW} onClose={() => {}} onResolve={vi.fn()} />);
    expect(dom.document.body.textContent).toContain('Marked as seen');
    expect(button('Mark as seen')).toBeUndefined();
  });
});

describe('who sees it', () => {
  it('a staff login gets the plain note and the page makes no request', async () => {
    state.user = { roles: ['STAFF'] };
    await mount(<MemoryRouter><TillBills /></MemoryRouter>);
    await flush();
    expect(dom.document.body.textContent).toContain('Till bills are for the owner');
    expect(state.calls).toHaveLength(0);
  });

  it('the owner page reads the list as GET and shows it', async () => {
    state.answers.till_exceptions_list = { data: { open_count: 1, refused_open: 1, items: [refused] }, error: null };
    state.tables.till_bill_exceptions = { data: null, count: 0, error: null };
    await mount(<MemoryRouter><TillBills /></MemoryRouter>);
    await flush();
    expect(dom.document.body.textContent).toContain('Rice 5 kg had no stock left');
    expect(state.calls[0]).toMatchObject({ rpc: 'till_exceptions_list', args: { p_status: 'OPEN' }, opts: { get: true } });
  });
});

describe('Sales banner', () => {
  const b = (summary, hiddenAt = null) => text(renderToStaticMarkup(
    <TillRefusedBannerView summary={summary} hiddenAt={hiddenAt} onReview={() => {}} onClose={() => {}} />));
  it('only while a bill is refused; flagged-only and no-till shops see nothing', () => {
    expect(b({ hasTill: true, openCount: 8, refusedOpen: 2 })).toContain('2 bills from your tills were refused.');
    expect(b({ hasTill: true, openCount: 8, refusedOpen: 2 })).toContain('Review till bills');
    expect(b({ hasTill: true, openCount: 6, refusedOpen: 0 })).toBe('');
    expect(b({ hasTill: false, openCount: 0, refusedOpen: 0 })).toBe('');
    expect(b(null)).toBe('');
  });
  it('closed: hidden until the refused count changes', () => {
    expect(b({ hasTill: true, openCount: 8, refusedOpen: 2 }, '2')).toBe('');
    expect(b({ hasTill: true, openCount: 9, refusedOpen: 3 }, '2')).toContain('3 bills from your tills were refused.');
  });
});

describe('menu row', () => {
  const Probe = ({ enabled, out }) => { out.v = useTillSummary('t1', { enabled }); return null; };

  it('a shop with no till: no row, no count, and only the two check reads', async () => {
    state.answers.till_exceptions_list = { data: { open_count: 0, refused_open: 0, items: [] }, error: null };
    state.tables.till_sales = { data: [], error: null };
    const out = {};
    await mount(<Probe enabled out={out} />);
    await flush();
    expect(out.v.data).toEqual({ hasTill: false, openCount: 0, refusedOpen: 0 });
    expect(state.calls.map((c) => c.rpc || c.from)).toEqual(['till_exceptions_list', 'till_sales']);
    const items = buildNavGroupsForTest({ showTillBills: false });
    expect(items.find((i) => i.key === 'till-bills').hidden).toBe(true);
  });

  it('a login that may not review: nothing asked at all', async () => {
    const out = {};
    await mount(<Probe enabled={false} out={out} />);
    await flush();
    expect(out.v.data).toBe(null);
    expect(state.calls).toHaveLength(0);
  });

  it('a till shop: the row shows under Sales', async () => {
    state.answers.till_exceptions_list = { data: { open_count: 8, refused_open: 2, items: [{ id: 'x' }] }, error: null };
    const out = {};
    await mount(<Probe enabled out={out} />);
    await flush();
    expect(out.v.data).toEqual({ hasTill: true, openCount: 8, refusedOpen: 2 });
    expect(state.calls).toHaveLength(1);
    const items = buildNavGroupsForTest({ showTillBills: true });
    const i = items.findIndex((x) => x.key === 'till-bills');
    expect(items[i - 1].key).toBe('sales');
    expect(items[i]).toMatchObject({ label: 'Till bills', path: '/sales/till-bills', hidden: false, sub: true });
  });
});
