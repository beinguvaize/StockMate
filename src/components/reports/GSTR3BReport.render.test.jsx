import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

// The page as drawn (boards A–E). Server reads are stubbed; no figure here is
// worked out by the page.
const st = {};
const ok = (v) => ({ loading: false, error: null, refetch() {}, ...v });
vi.mock('../../lib/supabase', () => ({ supabase: { rpc: () => { throw new Error('no server calls in this test'); } } }));
vi.mock('react-router-dom', () => ({ useNavigate: () => () => {}, useSearchParams: () => [new URLSearchParams('from=2026-11-01&to=2026-11-30')] }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ businessProfile: { name: 'Sample Shop', gst_no: st.gstin }, currentTenant: {} }) }));
vi.mock('./useGstr3bOutward', () => ({
  default: () => ok({ outward: st.outward, loading: !!st.loading, error: st.error || null }),
  useGstr3bInward: () => ok({ inward: st.inward }),
  useGstr1Outward: () => ok({ gstr1: null }),
  useGstr3bSetoff: () => ok({ setoff: st.setoff }),
}));

// The rows as drawn, with what each was given: the ledger's own table is read from it.
vi.mock('./Gstr3bParts.jsx', async (real) => {
  const parts = await real();
  return { ...parts, SectionRow: (p) => { (st.sections ||= {})[p.id] = p; return parts.SectionRow(p); } };
});

globalThis.React = React;
const { default: GSTR3BReport } = await import('./GSTR3BReport.jsx');
const { SectionRow } = await import('./Gstr3bParts.jsx');
const { tableHtml } = await import('./gstr3bScreen.js');

const outward = { section3_1: { a: { taxable: 1000, igst: 0, cgst: 90, sgst: 90 } }, section3_2: [], counts: {}, unknown: {}, saved_tax_no_rate: {} };
const inward = { itc: { igst: 0, cgst: 50, sgst: 50, cess: 0 }, recorded: { bills: 7 } };
const setoff = {
  liability: { igst: 0, cgst: 90, sgst: 90, cess: 0 }, paid_via_itc: { igst: 0, cgst: 50, sgst: 50, cess: 0 },
  itc_used: { igst: 0, cgst: 50, sgst: 50, cess: 0 }, cash: { igst: 0, cgst: 40, sgst: 40, cess: 0 }, cash_total: 80,
  leftover: { igst: 0, cgst: 0, sgst: 0, cess: 0 }, leftover_total: 0,
};
const render = () => renderToStaticMarkup(<GSTR3BReport />);

beforeEach(() => { Object.assign(st, { outward, inward, setoff, gstin: '32ABCDE1234F1Z5', loading: false, error: null }); });

describe('GSTR-3B page', () => {
  it('board A: the sum from the server, status list, seven closed section rows, foot note', () => {
    const h = render();
    expect(h).toContain('Net tax to pay for November');
    expect(h).toContain('₹80.00');
    expect(h).toContain('Tax on your sales');
    expect(h).toContain('Tax already paid on purchases (ITC)');
    expect(h).toContain('1 Nov – 30 Nov 2026');
    expect(h).toContain('Sample Shop · GSTIN 32ABCDE1234F1Z5');
    expect(h.match(/aria-expanded="false" aria-controls="gstr3b-sec-/g)).toHaveLength(7);
    for (const t of ['Tax on your sales', 'Sales to other states', 'Credit from purchases', 'Tax payment',
      'Credit ledger', 'Set-off and cash payable', 'Check against GSTR-1', 'The return', 'How it adds up']) expect(h).toContain(t);
    expect(h).toContain('Figures are estimates. File the official GSTR-3B on the GST portal.');
    expect(h).toContain('Print');
    expect(h).toContain('Download');
    expect(h).toContain('Share with CA');
    expect(h).toContain('Previous month');
  });

  it('board D: load failed shows the server reason and Retry; no exports, no zeros, no foot', () => {
    st.error = 'canceling statement due to statement timeout';
    const h = render();
    expect(h).toContain('GSTR-3B could not load');
    expect(h).toContain('canceling statement due to statement timeout');
    expect(h).toContain('Retry');
    expect(h).not.toContain('Share with CA');
    expect(h).not.toContain('Print');
    expect(h).not.toContain('Figures are estimates');
    expect(h).not.toContain('₹0.00');
    expect(h).toContain('Previous month');
  });

  it('more credit returned than claimed: the credit ledger shows it owed as tax and closes at 0, on screen and in print', () => {
    st.inward = { itc: { igst: 0, cgst: -20, sgst: 50, cess: 0 }, itc_before_returns: { igst: 0, cgst: 100, sgst: 50 } };
    st.setoff = { ...setoff,
      liability: { igst: 0, cgst: 110, sgst: 90, cess: 0 }, paid_via_itc: { igst: 0, cgst: 0, sgst: 50, cess: 0 },
      itc_used: { igst: 0, cgst: 0, sgst: 50, cess: 0 }, cash: { igst: 0, cgst: 110, sgst: 40, cess: 0 }, cash_total: 150,
      reversal_owed: { igst: 0, cgst: 20, sgst: 0, cess: 0 } };
    render();
    const { tab, desc } = st.sections.ledger;
    expect(tab.data.find((r) => r.key === 'cgst')).toMatchObject({ availed: 100, reversed: 120, owed: 20, utilised: 0, closing: 0 });
    expect(tab.totals).toMatchObject({ owed: 20, closing: 0 });
    expect(tab.columns.map((c) => c.key)).toEqual(['head', 'opening', 'availed', 'reversed', 'owed', 'utilised', 'closing']);
    expect(desc).toContain('owed as tax');
    const print = tableHtml(tab);
    expect(print).toContain('Owed as tax');
    expect(print).not.toContain('-20.00');
  });

  it('nothing owed back: the credit ledger keeps its six columns', () => {
    render();
    expect(st.sections.ledger.tab.columns.map((c) => c.key)).toEqual(['head', 'opening', 'availed', 'reversed', 'utilised', 'closing']);
  });

  it('set-off not answered: the sum shows dashes, never tax minus credit', () => {
    st.setoff = null;
    const h = render();
    expect(h).not.toContain('₹80.00');
    expect(h).toContain('—');
  });

  it('board E: a shop set to charge no GST shows the server note, as today', () => {
    st.gstin = '';
    st.outward = { ...outward, section3_1: {}, no_gst_shop: { bills: 2, returns: 0, value: 130 } };
    const h = render();
    expect(h).toContain('Sample Shop · no GSTIN saved');
    expect(h).toContain('This shop is set to charge no GST: 2 bills (₹130.00) are not in 3.1.');
  });

  it('board C: purchases with no GST recorded are amber in the status list with See them', () => {
    st.inward = { ...inward, not_recorded: { bills: 3, lines: 3, value: 900 } };
    const h = render();
    expect(h).toContain('3 bills');
    expect(h).toContain('See them ›');
  });

  it('an open section is a labelled region with its bar, Export menu and table', () => {
    const tab = { label: 'T', data: [{ a: 'x', b: 1 }], totals: { b: 1 },
      columns: [{ key: 'a', label: 'A' }, { key: 'b', label: 'B', type: 'currency', align: 'right' }] };
    const h = renderToStaticMarkup(<SectionRow id="t" title="Title" no="9" desc="d" fig={{ fig: 1, sub: 's' }}
      open onToggle={() => {}} tab={tab} bar="1 records" exportCtx={{ title: 'GSTR-3B', letterhead: {} }} />);
    expect(h).toContain('aria-expanded="true"');
    expect(h).toContain('role="region"');
    expect(h).toContain('aria-labelledby="gstr3b-sec-t-btn"');
    expect(h).toContain('Export');
    expect(h).toContain('1 records');
  });
});
