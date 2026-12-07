import React, { useMemo } from 'react';
import { useNavigate } from 'react-router-dom';
import { Section4Reminders } from './gstr3bReminders';
import { useTenant } from '../../context/TenantContext';
import useGstr3bOutward, { useGstr3bInward, useGstr1Outward, useGstr3bSetoff } from './useGstr3bOutward';
import { loadError } from '../../lib/reportsView';
import PremiumReportView from './PremiumReportView';
import ReportPeriodBar, { useReportPeriod } from './ReportPeriodBar';
import { ReportButton, Banner } from './frame';
import {
  FileCheck, TrendingUp, Package, Globe, CheckCircle2,
  Landmark, Wallet, ArrowDownToLine, ArrowUpFromLine, Tag
} from 'lucide-react';
import { formatINR, round2 } from '../../utils/financialCalculations';
import { buildGSTR3B, gstr1FromServer, downloadGSTR3BJSON, downloadGSTR3BExcel, shareGSTWithCA } from '../../utils/gstReporting';
import { Download, Share2, AlertTriangle } from 'lucide-react';
import { filingPeriod } from '../../lib/gstPeriod';

/**
 * GSTR-3B — Monthly Summary Return
 * --------------------------------
 * Consolidated monthly return covering:
 *   Section 3.1: Outward supplies by taxability
 *   Section 3.2: Inter-state supplies to unregistered/composition/UIN
 *   Section 4:   Eligible ITC
 *   Section 5:   Exempt/nil-rated/non-GST inward supplies
 *   Section 6.1: Tax payable vs Tax paid
 */
const GSTR3BReport = () => {
  const { businessProfile } = useTenant();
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

  // ITC utilisation ledger — mirrors the electronic credit ledger:
  // Opening + Availed − Reversed − Utilised = Closing, per head.
  // Opening starts at 0 (the app does not yet carry a prior-period ITC balance).
  // "Utilised" is still keyed by the tax paid (setoff.viaItc), as before this
  // change; the credit actually used per head is setoff.itcUsed (not yet
  // switched: see the open note on the ITC ledger).
  const itcLedgerRows = useMemo(() => {
    const A = gstr3b.section4?.[0] || {}; // ITC available (gross)
    const B = gstr3b.section4?.[1] || {}; // ITC reversed
    const heads = [
      { head: 'Integrated Tax (IGST)', k: 'integratedTax', uk: 'igst' },
      { head: 'Central Tax (CGST)',    k: 'centralTax',    uk: 'cgst' },
      { head: 'State/UT Tax (SGST)',   k: 'stateTax',      uk: 'sgst' },
      { head: 'Cess',                  k: 'cess',          uk: 'cess' },
    ];
    return heads.map(({ head, k, uk }) => {
      const opening = 0;
      const availed = round2(A[k] || 0);
      const reversed = round2(B[k] || 0);
      const utilised = round2(setoff.viaItc?.[uk] || 0);
      const closing = round2(opening + availed - reversed - utilised);
      return { head, opening, availed, reversed, utilised, closing };
    });
  }, [gstr3b, setoff]);

  const netShown = (v) => (v === null || v === undefined ? '—' : formatINR(v));

  // KPIs across all tabs
  const kpis = useMemo(() => ([
    {
      id: 'turnover', label: 'Taxable Turnover', value: gstr3b.summary.totalTurnover,
      trend: 0, trendDir: 'up', color: 'indigo',
      chartData: [{ value: gstr3b.summary.totalTurnover }],
    },
    {
      id: 'gross', label: 'Gross Tax (Outward)', value: gstr3b.summary.grossTax,
      trend: 0, trendDir: 'up', color: 'rose',
      chartData: [{ value: gstr3b.summary.grossTax }],
    },
    {
      id: 'itc', label: 'Total ITC Claimed', value: gstr3b.summary.totalITC,
      trend: 0, trendDir: 'up', color: 'emerald',
      chartData: [{ value: gstr3b.summary.totalITC }],
    },
    {
      id: 'net', label: 'Net Tax Payable (Cash)', value: gstr3b.summary.netTaxDue ?? 0,
      trend: 0,
      trendDir: gstr3b.summary.netTaxDue > 0 ? 'up' : 'down',
      color: gstr3b.summary.netTaxDue > 0 ? 'amber' : 'emerald',
      chartData: [{ value: gstr3b.summary.netTaxDue ?? 0 }],
    },
  ]), [gstr3b]);

  // --- Section 3.1: Outward supplies ---
  const section3_1Tab = {
    id: 'GSTR3B_3_1',
    label: '3.1 — Outward Supplies',
    icon: <ArrowUpFromLine size={18} />,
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
    kpis,
  };

  // --- Section 3.2: Inter-state supplies ---
  const section3_2Tab = {
    id: 'GSTR3B_3_2',
    label: '3.2 — Inter-State',
    icon: <Globe size={18} />,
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
    kpis,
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
    icon: <ArrowDownToLine size={18} />,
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
    icon: <Wallet size={18} />,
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
    kpis,
  };

  // --- Set-off worksheet (formal — no chart) ---
  const setoffTab = {
    id: 'GSTR3B_SETOFF',
    label: 'Set-off & Cash Payable',
    icon: <Landmark size={18} />,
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
    kpis,
  };

  // --- GSTR-1 ↔ 3B ↔ Books tie-out (formal — no chart) ---
  const tieoutTab = {
    id: 'GSTR3B_TIEOUT',
    label: 'Reconciliation (1 ↔ 3B)',
    icon: <FileCheck size={18} />,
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
    kpis,
  };

  // --- ITC utilisation ledger (formal — no chart) ---
  const itcLedgerTab = {
    id: 'GSTR3B_ITC_LEDGER',
    label: 'ITC Ledger',
    icon: <ArrowDownToLine size={18} />,
    data: itcLedgerRows,
    loading,
    totals: {
      opening:  round2(itcLedgerRows.reduce((a, r) => a + r.opening, 0)),
      availed:  round2(itcLedgerRows.reduce((a, r) => a + r.availed, 0)),
      reversed: round2(itcLedgerRows.reduce((a, r) => a + r.reversed, 0)),
      utilised: round2(itcLedgerRows.reduce((a, r) => a + r.utilised, 0)),
      closing:  round2(itcLedgerRows.reduce((a, r) => a + r.closing, 0)),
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
      { key: 'utilised', label: 'Utilised', type: 'currency', align: 'right', width: 140,
        render: (val) => val > 0 ? <span className="font-semibold tabular-nums">({formatINR(val)})</span> : '—' },
      { key: 'closing',  label: 'Closing Balance', type: 'currency', align: 'right', width: 160,
        render: (val) => <span className="font-semibold tabular-nums text-ink">{formatINR(val)}</span> },
    ],
    kpis,
  };

  const gstin = businessProfile?.gst_no || businessProfile?.gstin || '';
  const gstLoadError = loadError(rdErr1, rdErr2, rdErr3, rdErr4);
  // Hidden while a load has failed: an export or a banner of zeros would
  // read as a real return.
  const fp = filingPeriod(period.range);
  const nrSales = gstr3b.notRecorded?.sales || {};
  const exportBar = gstLoadError ? null : (
    <div className="no-print mb-3.5 flex flex-wrap justify-end gap-2">
      <ReportButton tone="ghost" icon={Download} onClick={() => downloadGSTR3BExcel(gstr3b, { gstin, fp })}>Excel Summary</ReportButton>
      <ReportButton tone="dark" icon={Download} onClick={() => downloadGSTR3BJSON(gstr3b, { gstin, fp })}>Portal JSON</ReportButton>
      <ReportButton tone="ghost" icon={Share2} onClick={() => shareGSTWithCA({ kind: 'GSTR-3B', gstin, fp, totals: { taxable: gstr3b.summary.totalTurnover, cgst: gstr3b.section3_1?.[0]?.centralTax, sgst: gstr3b.section3_1?.[0]?.stateTax, igst: gstr3b.section3_1?.[0]?.integratedTax } })}>
        Share with CA
      </ReportButton>
    </div>
  );
  const fig = (label, value, cls) => (
    <div>
      <small className="block font-tight text-[10.5px] font-semibold uppercase tracking-[0.06em] text-mute">{label}</small>
      <b className={`mt-0.5 block font-tight text-[15px] font-semibold tabular-nums ${cls}`}>{value}</b>
    </div>
  );
  return (
    <div>
      {exportBar}
      <ReportPeriodBar {...period} />

      {!gstLoadError && nrSales.bills > 0 && (
        <Banner tone="amber" icon={AlertTriangle}>
          GST rate not recorded on
          {nrSales.bills > 0 && <> {nrSales.bills} sale{nrSales.bills === 1 ? '' : 's'} ({formatINR(nrSales.value)})</>}
.
          {' '}No tax is assumed for them: they are left out of 3.1(a). Set the GST on those bills before filing.
          {/* Purchases with no GST: the section 4 reminder line, which opens them. */}
        </Banner>
      )}
      {!gstLoadError && nrSales.savedTaxIncluded?.bills > 0 && (
        <Banner tone="amber" icon={AlertTriangle}>
          {nrSales.savedTaxIncluded.bills} sale{nrSales.savedTaxIncluded.bills === 1 ? '' : 's'} with no GST rate but a saved tax amount
          {' '}({formatINR(nrSales.savedTaxIncluded.tax)} tax on {formatINR(nrSales.savedTaxIncluded.taxable)}) {nrSales.savedTaxIncluded.bills === 1 ? 'is' : 'are'} counted in 3.1(a) as saved.
          {' '}In GSTR-1 their rate shows as "Not recorded".
        </Banner>
      )}

      {!gstLoadError && !loading && (gstr3b.outwardNote || gstr3b.inwardNote) && (
        <p className="no-print mb-3 text-[12.5px] leading-snug text-mute">{[gstr3b.outwardNote, gstr3b.inwardNote].filter(Boolean).join(' ')}</p>
      )}

      {/* Compliance summary banner (reports-21) */}
      {!gstLoadError && (
        <div className="no-print mb-4 flex items-center gap-3 rounded-[14px] border border-[#CDEBD8] bg-good-soft px-3.5 py-3">
          <span className="grid h-[34px] w-[34px] shrink-0 place-items-center rounded-[10px] bg-surface text-ink-2" aria-hidden="true"><CheckCircle2 size={17} /></span>
          <div className="grid flex-1 grid-cols-2 gap-4 md:grid-cols-4">
            {fig('Taxable Turnover', formatINR(gstr3b.summary.totalTurnover), 'text-ink')}
            {fig('Gross Tax', formatINR(gstr3b.summary.grossTax), 'text-bad-text')}
            {fig('ITC Available', formatINR(gstr3b.summary.totalITC), 'text-good-text')}
            {fig('Net Payable', netShown(gstr3b.summary.netTaxDue), 'text-amber-text')}
          </div>
        </div>
      )}

      <PremiumReportView error={gstLoadError} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); rdRe4(); }} title="GSTR-3B" tabs={[section3_1Tab, section3_2Tab, section4Tab, itcLedgerTab, setoffTab, section6_1Tab, tieoutTab]} />
    </div>
  );
};

export default GSTR3BReport;
