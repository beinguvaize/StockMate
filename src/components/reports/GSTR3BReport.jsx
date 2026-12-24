import React, { useMemo, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { Section4Reminders } from './gstr3bReminders';
import { useTenant } from '../../context/TenantContext';
import useGstr3bOutward, { useGstr3bInward, useGstr1Outward, useGstr3bSetoff } from './useGstr3bOutward';
import { loadError } from '../../lib/reportsView';
import { useReportPeriod } from './ReportPeriodBar';
import { ReportTitle, ReportButton, Banner, ErrorBlock } from './frame';
import { Printer, Share2, AlertTriangle, Info } from 'lucide-react';
import { formatINR, round2 } from '../../utils/financialCalculations';
import { buildGSTR3B, buildItcLedger, gstr1FromServer, downloadGSTR3BJSON, downloadGSTR3BExcel, shareGSTWithCA } from '../../utils/gstReporting';
import { filingPeriod } from '../../lib/gstPeriod';
import { printReport, letterheadFrom } from '../../lib/reportExport';
import { reminderLines } from './gstr3bReminders';
import {
  heroSum, heroLabel, periodDates, stepperLabel, stepMonth, presetFor, periodMenuLabel,
  sectionFigures, returnPrintHtml,
} from './gstr3bScreen';
import { PeriodControls, DownloadMenu, Hero, SectionRow, SectionGroup } from './Gstr3bParts';

/**
 * GSTR-3B — Monthly Summary Return (web redesign, approved 7 Dec: boards A–E)
 * --------------------------------
 * The net tax to pay as one sum at the top (the server set-off), a status
 * list beside it, then each section as a row that opens in place, in two
 * groups: the return, and how it adds up. Every table, total, note, reminder
 * and export the tabbed screen had is kept.
 *
 * Consolidated monthly return covering:
 *   Section 3.1: Outward supplies by taxability
 *   Section 3.2: Inter-state supplies to unregistered/composition/UIN
 *   Section 4:   Eligible ITC
 *   Section 5:   Exempt/nil-rated/non-GST inward supplies
 *   Section 6.1: Tax payable vs Tax paid
 */
const GSTR3BReport = () => {
  const { businessProfile, currentTenant } = useTenant();
  const navigate = useNavigate();

  // Period scoping — GSTR-3B is a monthly return. Defaults to This Month.
  const period = useReportPeriod('THIS_MONTH');

  // Every figure is the server's, the same functions the phone reads:
  // outward tax (get_gstr3b_outward), input tax as each purchase bill saved it
  // (get_gstr3b_inward), GSTR-1 per bill for the tie-out (get_gstr1_outward),
  // and the credit set-off with the net tax to pay (get_gstr3b_setoff): the
  // tile, 6.1 and the set-off tab all show that one answer.
  const { outward, loading: l1, error: rdErr1, refetch: rdRe1 } = useGstr3bOutward(period.range.from, period.range.to);
  const { inward, loading: l2, error: rdErr2, refetch: rdRe2 } = useGstr3bInward(period.range.from, period.range.to);
  const { gstr1: g1Raw, loading: l3, error: rdErr3, refetch: rdRe3 } = useGstr1Outward(period.range.from, period.range.to);
  const { setoff: setoffRaw, loading: l4, error: rdErr4, refetch: rdRe4 } = useGstr3bSetoff(period.range.from, period.range.to);

  const loading = l1 || l2 || l3 || l4;

  const gstr3b = useMemo(() => buildGSTR3B(outward, inward, setoffRaw), [outward, inward, setoffRaw]);

  // The server's set-off (Sec 49 / Rule 88A). Not loaded: no rows, and the
  // screen shows the load error instead.
  const setoff = gstr3b.setoff;
  const setoffRows = useMemo(() => {
    if (!setoff.loaded) return [];
    const row = (head, h) => ({ head, liability: setoff.liability[h], viaItc: setoff.viaItc[h], cash: setoff.cash[h], carried: setoff.itcClosing[h] });
    return [
      row('Integrated Tax (IGST)', 'igst'),
      row('Central Tax (CGST)', 'cgst'),
      row('State/UT Tax (SGST)', 'sgst'),
      row('Cess', 'cess'),
    ];
  }, [setoff]);

  // GSTR-1 ↔ GSTR-3B tie-out — the auditor's cross-check that the outward
  // tax filed in GSTR-1 agrees with GSTR-3B 3.1. GSTR-1 has no credit-note
  // table yet, so its bills less the period's returns are compared with
  // 3.1(a) + (c) (taxable) and 3.1(a) (tax).
  const gstr1 = useMemo(() => gstr1FromServer(g1Raw), [g1Raw]);
  const tieoutRows = useMemo(() => {
    const a = gstr3b.section3_1?.[0] || {};
    const c = gstr3b.section3_1?.[2] || {};
    const out = { ...a, taxable: (a.taxable || 0) + (c.taxable || 0) };
    const t = gstr1.totals || {};
    const r = gstr1.returns || {};
    const g1 = {
      taxable: (t.taxable || 0) - (r.taxable || 0), igst: (t.igst || 0) - (r.igst || 0),
      cgst: (t.cgst || 0) - (r.cgst || 0), sgst: (t.sgst || 0) - (r.sgst || 0),
    };
    const row = (metric, a, b) => {
      const variance = round2((a || 0) - (b || 0));
      return { metric, gstr1: round2(a || 0), gstr3b: round2(b || 0), variance, status: Math.abs(variance) < 1 ? 'MATCHED' : 'REVIEW' };
    };
    return [
      row('Taxable Value (3.1 a + c)', g1.taxable, out.taxable),
      row('IGST', g1.igst, out.integratedTax),
      row('CGST', g1.cgst, out.centralTax),
      row('SGST / UTGST', g1.sgst, out.stateTax),
      row('Total Tax', (g1.igst || 0) + (g1.cgst || 0) + (g1.sgst || 0),
                       (out.integratedTax || 0) + (out.centralTax || 0) + (out.stateTax || 0)),
    ];
  }, [gstr3b, gstr1]);

  // ITC ledger per credit head; Utilised = server itc_used (see buildItcLedger).
  const itcLedgerRows = useMemo(() => buildItcLedger(gstr3b), [gstr3b]);

  // --- Section 3.1: Outward supplies ---
  const section3_1Tab = {
    id: 'GSTR3B_3_1',
    label: '3.1 — Outward Supplies',
    data: gstr3b.section3_1,
    loading,
    // The "rate not recorded" and "from saved bill tax" rows are information,
    // not part of the return (the second is already inside row (a)).
    totals: (() => {
      const rows = gstr3b.section3_1.filter((r) => !r.notRecorded && !r.info);
      return {
        taxable: round2(rows.reduce((a, r) => a + r.taxable, 0)),
        integratedTax: round2(rows.reduce((a, r) => a + r.integratedTax, 0)),
        centralTax: round2(rows.reduce((a, r) => a + r.centralTax, 0)),
        stateTax: round2(rows.reduce((a, r) => a + r.stateTax, 0)),
        cess: 0,
      };
    })(),
    columns: [
      { key: 'row', label: 'Nature of Supply', width: 380,
        render: (val) => <span className="font-semibold text-ink uppercase tracking-tight text-[12px]">{val}</span> },
      { key: 'taxable', label: 'Total Taxable Value', type: 'currency', align: 'right', width: 170, render: (val) => formatINR(val) },
      { key: 'integratedTax', label: 'IGST', type: 'currency', align: 'right', width: 140, render: (val) => val > 0 ? <span className="font-semibold text-bad-text">{formatINR(val)}</span> : '—' },
      { key: 'centralTax', label: 'CGST', type: 'currency', align: 'right', width: 140, render: (val) => val > 0 ? <span className="font-semibold text-amber-text">{formatINR(val)}</span> : '—' },
      { key: 'stateTax', label: 'SGST/UTGST', type: 'currency', align: 'right', width: 140, render: (val) => val > 0 ? <span className="font-semibold text-info-text">{formatINR(val)}</span> : '—' },
      { key: 'cess', label: 'Cess', type: 'currency', align: 'right', width: 100, render: (val) => val > 0 ? formatINR(val) : '—' },
    ],
  };

  // --- Section 3.2: Inter-state supplies ---
  const section3_2Tab = {
    id: 'GSTR3B_3_2',
    label: '3.2 — Inter-State',
    data: gstr3b.section3_2,
    loading,
    totals: {
      taxable: round2(gstr3b.section3_2.reduce((a, r) => a + r.taxable, 0)),
      igst: round2(gstr3b.section3_2.reduce((a, r) => a + r.igst, 0)),
    },
    columns: [
      { key: 'recipientType', label: 'Recipient Type', width: 180,
        render: (val) => <span className="inline-flex items-center gap-1.5 px-2 py-1 rounded-full text-[12px] font-semibold uppercase bg-accent-signature/10 text-amber-text">{val}</span> },
      { key: 'placeOfSupply', label: 'Place of Supply', width: 220,
        render: (val) => <span className="font-semibold text-ink">{val}</span> },
      { key: 'taxable', label: 'Taxable Value', type: 'currency', align: 'right', sortable: true, width: 160, render: (val) => formatINR(val) },
      { key: 'igst', label: 'IGST', type: 'currency', align: 'right', sortable: true, width: 140, render: (val) => <span className="font-semibold text-bad-text">{formatINR(val)}</span> },
    ],
    detailFields: [
      { key: 'taxable', label: 'Taxable Value', type: 'currency', isHero: true },
      { key: 'recipientType', label: 'Recipient Type' },
      { key: 'placeOfSupply', label: 'Place of Supply' },
      { key: 'igst', label: 'IGST', type: 'currency' },
    ],
  };

  // --- Section 4: ITC (board wpgst-07) ---
  // Shown in the drawn order A, B, D, C; gstr3b.section4 keeps A, B, C, D for
  // everything that reads it by index.
  const s4 = gstr3b.section4;
  const money4 = (val) => (val > 0 ? <span className="font-semibold text-ink-2">{formatINR(val)}</span> : '—');
  const netCell = (val) => <b className="tabular-nums">{formatINR(val || 0)}</b>;
  const cell4 = (val, r) => (r?.net ? netCell(val) : money4(val));
  const section4Tab = {
    id: 'GSTR3B_4',
    label: '4 — Input Tax Credit',
    data: [s4[0], s4[1], s4[3], s4[2]].filter(Boolean),
    loading,
    totals: null,
    boxSub: `From ${gstr3b.inwardRecordedBills || 0} purchase bill${gstr3b.inwardRecordedBills === 1 ? '' : 's'} with GST recorded`,
    before: !loading ? (
      <Section4Reminders reminders={gstr3b.inwardReminders} range={period.range} navigate={navigate} />
    ) : null,
    after: (
      <p className="mt-2.5 text-[12px] leading-snug text-mute">
        ITC is the GST each purchase bill saved. A bill with no GST recorded claims nothing; no rate is ever assumed.
      </p>
    ),
    columns: [
      { key: 'row', label: 'Details', width: 380,
        render: (val, r) => (
          <span className="block">
            <b className={`block font-tight text-[13px] font-semibold ${r?.net ? 'text-ink' : 'text-ink-2'}`}>{val}</b>
            {r?.sub && <small className="block text-[12px] font-normal text-mute">{r.sub}</small>}
          </span>
        ) },
      { key: 'integratedTax', label: 'IGST', type: 'currency', align: 'right', width: 150, render: cell4 },
      { key: 'centralTax', label: 'CGST', type: 'currency', align: 'right', width: 150, render: cell4 },
      { key: 'stateTax', label: 'SGST/UTGST', type: 'currency', align: 'right', width: 150, render: cell4 },
      { key: 'cess', label: 'Cess', type: 'currency', align: 'right', width: 100, render: cell4 },
    ],
  };

  // --- Section 6.1: Tax payment ---
  // Tax payable is the 3.1 tax of the head; paid via ITC and in cash are the
  // server's set-off, so the three columns add up across every row.
  const section6_1Tab = {
    id: 'GSTR3B_6_1',
    label: '6.1 — Tax Payment',
    data: setoff.loaded ? gstr3b.section6_1 : [],
    loading,
    totals: setoff.loaded ? {
      taxPayable: round2(gstr3b.section6_1.reduce((a, r) => a + r.taxPayable, 0)),
      paidThroughITC: round2(gstr3b.section6_1.reduce((a, r) => a + r.paidThroughITC, 0)),
      paidInCash: setoff.cashTotal,
    } : null,
    after: setoff.loaded && setoff.leftoverTotal > 0 ? (
      <p className="mt-2.5 text-[12px] leading-snug text-mute">
        Credit left after the set-off, carried to next month: {formatINR(setoff.leftoverTotal)}.
      </p>
    ) : null,
    columns: [
      { key: 'row', label: 'Description', width: 260,
        render: (val) => <span className="font-semibold text-ink uppercase tracking-tight text-[12px]">{val}</span> },
      { key: 'taxPayable', label: 'Tax Payable', type: 'currency', align: 'right', width: 170, render: (val) => <span className="font-semibold">{formatINR(val)}</span> },
      { key: 'paidThroughITC', label: 'Paid via ITC', type: 'currency', align: 'right', width: 170, render: (val) => val > 0 ? <span className="font-semibold text-good-text">{formatINR(val)}</span> : '—' },
      { key: 'paidInCash', label: 'Paid in Cash', type: 'currency', align: 'right', width: 170, render: (val) => val > 0 ? <span className="font-semibold text-amber-text">{formatINR(val)}</span> : '—' },
    ],
  };

  // --- Set-off worksheet (formal — no chart) ---
  const setoffTab = {
    id: 'GSTR3B_SETOFF',
    label: 'Set-off & Cash Payable',
    data: setoffRows,
    loading,
    totals: setoff.loaded ? {
      liability: round2(setoffRows.reduce((a, r) => a + r.liability, 0)),
      viaItc: round2(setoffRows.reduce((a, r) => a + r.viaItc, 0)),
      cash: setoff.cashTotal,
      carried: setoff.leftoverTotal,
    } : null,
    columns: [
      { key: 'head', label: 'Tax Head', width: 320,
        render: (val) => <span className="font-semibold text-ink uppercase tracking-tight text-[12px]">{val}</span> },
      { key: 'liability', label: 'Output Liability', type: 'currency', align: 'right', width: 180,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums">{formatINR(val)}</span> : '—' },
      { key: 'viaItc', label: 'Set-off via ITC', type: 'currency', align: 'right', width: 180,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums text-good-text">({formatINR(val)})</span> : '—' },
      { key: 'cash', label: 'Payable in Cash', type: 'currency', align: 'right', width: 180,
        render: (val) => <span className={`font-semibold tabular-nums ${val > 0 ? 'text-amber-text' : 'text-good-text'}`}>{formatINR(val)}</span> },
      { key: 'carried', label: 'Credit Carried Forward', type: 'currency', align: 'right', width: 190,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums text-good-text">{formatINR(val)}</span> : '—' },
    ],
  };

  // --- GSTR-1 ↔ 3B ↔ Books tie-out (formal — no chart) ---
  const tieoutTab = {
    id: 'GSTR3B_TIEOUT',
    label: 'Reconciliation (1 ↔ 3B)',
    data: tieoutRows,
    loading,
    totals: {
      gstr1: round2(tieoutRows.find(r => r.metric === 'Total Tax')?.gstr1 || 0),
      gstr3b: round2(tieoutRows.find(r => r.metric === 'Total Tax')?.gstr3b || 0),
    },
    columns: [
      { key: 'metric', label: 'Particular', width: 240,
        render: (val) => <span className="font-semibold text-ink uppercase tracking-tight text-[12px]">{val}</span> },
      { key: 'gstr1', label: 'GSTR-1', type: 'currency', align: 'right', width: 170,
        render: (val) => <span className="font-semibold tabular-nums">{formatINR(val)}</span> },
      { key: 'gstr3b', label: 'GSTR-3B (3.1)', type: 'currency', align: 'right', width: 170,
        render: (val) => <span className="font-semibold tabular-nums">{formatINR(val)}</span> },
      { key: 'variance', label: 'Variance', type: 'currency', align: 'right', width: 150,
        render: (val) => <span className={`font-semibold tabular-nums ${Math.abs(val) < 1 ? 'text-good-text' : 'text-bad-text'}`}>{val < 0 ? `(${formatINR(Math.abs(val))})` : formatINR(val)}</span> },
      { key: 'status', label: 'Status', align: 'center', width: 120,
        render: (val) => <span className={`font-semibold text-[11.5px] uppercase tracking-[0.07em] ${val === 'MATCHED' ? 'text-good-text' : 'text-bad-text'}`}>{val}</span> },
    ],
  };

  // --- ITC utilisation ledger (formal — no chart) ---
  // "Owed as tax" shows only when a head has more credit reversed than claimed:
  // the server adds that excess to the tax and carries no credit below 0.
  const ledgerOwed = itcLedgerRows.some((r) => r.owed > 0);
  const itcLedgerTab = {
    id: 'GSTR3B_ITC_LEDGER',
    label: 'ITC Ledger',
    data: itcLedgerRows,
    loading,
    totals: {
      opening:  round2(itcLedgerRows.reduce((a, r) => a + r.opening, 0)),
      availed:  round2(itcLedgerRows.reduce((a, r) => a + r.availed, 0)),
      reversed: round2(itcLedgerRows.reduce((a, r) => a + r.reversed, 0)),
      ...(ledgerOwed ? { owed: round2(itcLedgerRows.reduce((a, r) => a + r.owed, 0)) } : {}),
      utilised: setoff.loaded ? round2(itcLedgerRows.reduce((a, r) => a + r.utilised, 0)) : null,
      closing:  setoff.loaded ? round2(itcLedgerRows.reduce((a, r) => a + r.closing, 0)) : null,
    },
    columns: [
      { key: 'head', label: 'Tax Head', width: 240,
        render: (val) => <span className="font-semibold text-ink uppercase tracking-tight text-[12px]">{val}</span> },
      { key: 'opening',  label: 'Opening',  type: 'currency', align: 'right', width: 130,
        render: (val) => <span className="tabular-nums text-body">{formatINR(val)}</span> },
      { key: 'availed',  label: 'Availed',  type: 'currency', align: 'right', width: 140,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums text-good-text">{formatINR(val)}</span> : '—' },
      { key: 'reversed', label: 'Reversed', type: 'currency', align: 'right', width: 140,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums text-bad-text">({formatINR(val)})</span> : '—' },
      ...(ledgerOwed ? [{ key: 'owed', label: 'Owed as tax', type: 'currency', align: 'right', width: 140,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums text-amber-text">{formatINR(val)}</span> : '—' }] : []),
      { key: 'utilised', label: 'Utilised', type: 'currency', align: 'right', width: 140,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums">({formatINR(val)})</span> : '—' },
      { key: 'closing',  label: 'Closing Balance', type: 'currency', align: 'right', width: 160,
        render: (val) => (val === null || val === undefined ? '—' : <span className="font-semibold tabular-nums text-ink">{formatINR(val)}</span>) },
    ],
  };


  const gstin = businessProfile?.gst_no || businessProfile?.gstin || '';
  const gstLoadError = loadError(rdErr1, rdErr2, rdErr3, rdErr4);
  const retry = () => { rdRe1(); rdRe2(); rdRe3(); rdRe4(); };
  const fp = filingPeriod(period.range);
  const nrSales = gstr3b.notRecorded?.sales || {};
  const letterhead = letterheadFrom(businessProfile || {}, currentTenant || {});
  const exportCtx = { title: 'GSTR-3B', letterhead };

  // Period: the month stepper, the presets and From / To, as before.
  const onPreset = (id) => period.applyPreset(id);
  const setRange = (next) => { period.setRange(next); period.setPreset(presetFor(period.presets, next)); };
  const onStep = (d) => { const r = stepMonth(period.range, d); if (r) setRange(r); };

  // The sum at the top and each section's figure.
  const sum = heroSum(setoff);
  const figs = sectionFigures({ gstr3b, setoff, tieoutRows, itcLedgerRows });
  const label = heroLabel(period.range);

  // Status list: counts the screen already had (section 4 line and reminder).
  const nrLine = reminderLines(gstr3b.inwardReminders, period.range).find((l) => l.key === 'not-recorded');
  const nrBills = gstr3b.inwardReminders?.notRecorded?.bills || 0;
  const status = [
    { label: 'Period', value: periodDates(period.range) },
    { label: 'Taxable turnover', value: formatINR(gstr3b.summary.totalTurnover), loads: true },
    { label: 'Purchase bills with GST', value: String(gstr3b.inwardRecordedBills || 0), loads: true },
    nrBills > 0
      ? { label: 'Purchases with no GST recorded', value: `${nrBills} bill${nrBills === 1 ? '' : 's'}`, amber: true, loads: true,
          action: nrLine ? { label: 'See them ›', run: () => navigate(nrLine.to, nrLine.state ? { state: nrLine.state } : undefined) } : null }
      : { label: 'Purchases with no GST recorded', value: 'None', loads: true },
  ];

  const notes = !loading ? [gstr3b.outwardNote, gstr3b.inwardNote].filter(Boolean).join(' ') : '';
  const s4Note = 'ITC is the GST each purchase bill saved. A bill with no GST recorded claims nothing; no rate is ever assumed.';
  const carriedNote = setoff.loaded && setoff.leftoverTotal > 0
    ? `Credit left after the set-off, carried to next month: ${formatINR(setoff.leftoverTotal)}.` : '';
  const foot = 'Figures are estimates. File the official GSTR-3B on the GST portal.';

  const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;
  const records = (tab) => `${(tab.data || []).length} records`;
  const groups = [
    { title: 'The return', note: 'The sections you copy into the GST portal', sections: [
      { id: '3_1', title: 'Tax on your sales', no: '3.1', tab: section3_1Tab,
        desc: `Outward supplies, five portal rows${nrSales.bills > 0 ? ` · ${plural(nrSales.bills, 'sale')} left out, rate not recorded` : ''}`,
        bar: `${section3_1Tab.data.length} rows · totals add rows (a) to (e)` },
      { id: '3_2', title: 'Sales to other states', no: '3.2', tab: section3_2Tab,
        desc: 'Inter-state supplies to unregistered buyers', bar: records(section3_2Tab) },
      { id: '4', title: 'Credit from purchases', no: '4', tab: section4Tab,
        desc: `Input tax credit (ITC) from ${section4Tab.boxSub.replace(/^From /, '')}`,
        bar: `${section4Tab.boxSub} · shown in the order A, B, D, C`,
        before: section4Tab.before, after: section4Tab.after, printNotes: [s4Note] },
      { id: '6_1', title: 'Tax payment', no: '6.1', tab: section6_1Tab,
        desc: 'Tax payable, paid through credit and paid in cash', bar: records(section6_1Tab),
        after: section6_1Tab.after, printNotes: [carriedNote] },
    ] },
    { title: 'How it adds up', note: 'Working papers for you or your CA', sections: [
      { id: 'ledger', title: 'Credit ledger', no: 'ITC ledger', tab: itcLedgerTab,
        desc: ledgerOwed
          ? 'Opening + availed − reversed + owed as tax − utilised = closing, per tax head'
          : 'Opening + availed − reversed − utilised = closing, per tax head', bar: records(itcLedgerTab) },
      { id: 'setoff', title: 'Set-off and cash payable', no: 'Sec 49', tab: setoffTab,
        desc: 'How the credit is used against each tax head', bar: records(setoffTab) },
      { id: 'tieout', title: 'Check against GSTR-1', no: '1 ↔ 3B', tab: tieoutTab,
        desc: 'Sales bills in GSTR-1 against 3.1 of this return', bar: records(tieoutTab) },
    ] },
  ];
  const figKey = { '3_1': '3_1', '3_2': '3_2', 4: '4', '6_1': '6_1', ledger: 'ledger', setoff: 'setoff', tieout: 'tieout' };

  // More than one section may be open; all start closed (board A).
  const [openIds, setOpenIds] = useState(() => new Set());
  const toggle = (id) => setOpenIds((prev) => { const n = new Set(prev); if (n.has(id)) n.delete(id); else n.add(id); return n; });

  // Print: the whole return, every section open.
  const printAll = () => printReport({
    title: `GSTR-3B — ${stepperLabel(period.range)}`,
    subtitle: [businessProfile?.name, gstin ? `GSTIN ${gstin}` : 'no GSTIN saved'].filter(Boolean).join(' · '),
    letterhead,
    html: returnPrintHtml({
      label, sum,
      status: status.map((r) => [r.label, r.value]),
      notes: [notes],
      groups,
      foot,
    }),
  });

  const subtitle = [businessProfile?.name, gstin ? `GSTIN ${gstin}` : 'no GSTIN saved'].filter(Boolean).join(' · ');

  return (
    <div className="pb-16">
      <ReportTitle
        title="GSTR-3B"
        subtitle={subtitle}
        className="items-end"
        actions={<>
          <PeriodControls presets={period.presets} preset={period.preset} range={period.range}
            menuLabel={periodMenuLabel(period.presets, period.range)} stepLabel={stepperLabel(period.range)}
            onPreset={onPreset} onStep={onStep}
            onFrom={(v) => setRange({ ...period.range, from: v })} onTo={(v) => setRange({ ...period.range, to: v })} />
          {/* Hidden while a load has failed: an export of zeros would read as a real return. */}
          {!gstLoadError && <>
            <span className="mx-1 hidden h-6 w-px bg-line sm:block" aria-hidden="true" />
            <ReportButton tone="ghost" icon={Printer} className="h-[36px]" onClick={printAll}>Print</ReportButton>
            <DownloadMenu onExcel={() => downloadGSTR3BExcel(gstr3b, { gstin, fp })} onJSON={() => downloadGSTR3BJSON(gstr3b, { gstin, fp })} />
            <ReportButton tone="ghost" icon={Share2} className="h-[36px]" onClick={() => shareGSTWithCA({ kind: 'GSTR-3B', gstin, fp, totals: { taxable: gstr3b.summary.totalTurnover, cgst: gstr3b.section3_1?.[0]?.centralTax, sgst: gstr3b.section3_1?.[0]?.stateTax, igst: gstr3b.section3_1?.[0]?.integratedTax } })}>
              Share with CA
            </ReportButton>
          </>}
        </>}
      />

      {gstLoadError ? (
        <ErrorBlock title="GSTR-3B could not load" message={gstLoadError} onRetry={retry} />
      ) : (
        <>
          <Hero label={label} sum={sum} status={status} loading={loading} />

          {nrSales.bills > 0 && (
            <Banner tone="amber" icon={AlertTriangle} className="mt-3 mb-0">
              GST rate not recorded on {nrSales.bills} sale{nrSales.bills === 1 ? '' : 's'} ({formatINR(nrSales.value)}).
              {' '}No tax is assumed for them: they are left out of 3.1(a). Set the GST on those bills before filing.
            </Banner>
          )}
          {nrSales.savedTaxIncluded?.bills > 0 && (
            <Banner tone="amber" icon={AlertTriangle} className="mt-3 mb-0">
              {nrSales.savedTaxIncluded.bills} sale{nrSales.savedTaxIncluded.bills === 1 ? '' : 's'} with no GST rate but a saved tax amount
              {' '}({formatINR(nrSales.savedTaxIncluded.tax)} tax on {formatINR(nrSales.savedTaxIncluded.taxable)}) {nrSales.savedTaxIncluded.bills === 1 ? 'is' : 'are'} counted in 3.1(a) as saved.
              {' '}In GSTR-1 their rate shows as "Not recorded".
            </Banner>
          )}
          {notes && <p className="mx-0.5 mt-3 max-w-[110ch] text-[12.5px] leading-[1.45] text-mute">{notes}</p>}

          {groups.map((g, gi) => (
            <SectionGroup key={g.title} title={g.title} note={g.note} i={gi + 1}>
              {g.sections.map((sec) => (
                <SectionRow key={sec.id} id={sec.id} title={sec.title} no={sec.no} desc={sec.desc}
                  fig={figs[figKey[sec.id]]} open={openIds.has(sec.id)} onToggle={() => toggle(sec.id)}
                  loading={loading} tab={sec.tab} bar={sec.bar} before={sec.before} after={sec.after}
                  exportCtx={exportCtx} />
              ))}
            </SectionGroup>
          ))}

          <p className="m-rise mt-[22px] flex items-center gap-2.5 rounded-xl bg-[#FFF6DD] px-3.5 py-3 text-[13px] text-[#8A5A00]" style={{ '--i': 3 }}>
            <Info size={17} strokeWidth={2} className="shrink-0" aria-hidden="true" />{foot}
          </p>
        </>
      )}
    </div>
  );
};

export default GSTR3BReport;
