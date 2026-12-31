/**
 * /sync-diagnostics/rust-core: what the Rust core shadow has seen in THIS
 * browser (lib/rustcore). A developer diagnostics page for the demo shop only;
 * no menu item. Reads localStorage, makes no network call, loads no wasm.
 */
import React, { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { ArrowLeft, Copy, RefreshCw } from 'lucide-react';
import { useTenant } from '../context/TenantContext';
import {
  DEMO_TENANT_ID, FLAG_KEY, shadowEnabled, shadowStats, shadowDifferences, clearShadowRecord,
} from '../lib/rustcore/shadow';
import { DRIVE_FLAG_KEY, driveEnabled } from '../lib/rustcore/flag';
import { summarise, reportText } from '../lib/rustcore/report';

const APP_VERSION = import.meta.env?.VITE_APP_VERSION || 'dev';

function readAll(tenantId) {
  return { stats: shadowStats(), diffs: shadowDifferences(), on: shadowEnabled(tenantId), driveOn: driveEnabled(tenantId) };
}

const btn = 'flex items-center gap-2 px-3 py-2 rounded-pill border border-black/10 text-sm font-bold hover:bg-canvas/40 disabled:opacity-40';

const RustCoreDiagnostics = () => {
  const navigate = useNavigate();
  const { currentTenantId } = useTenant() || {};
  const [data, setData] = useState(() => readAll(currentTenantId));
  const [status, setStatus] = useState(null);

  if (currentTenantId !== DEMO_TENANT_ID) {
    return (
      <div className="p-6 max-w-3xl mx-auto">
        <p className="text-sm text-muted-foreground">This page is only for the demo shop.</p>
      </div>
    );
  }

  const refresh = () => setData(readAll(currentTenantId));
  const s = summarise(data.stats, data.diffs);

  const setSwitch = (on) => {
    try {
      if (on) localStorage.setItem(FLAG_KEY, '1');
      else localStorage.removeItem(FLAG_KEY);
      setStatus(on ? 'Switched on for this browser.' : 'Switched off for this browser.');
    } catch {
      setStatus('This browser does not allow saving the switch.');
    }
    refresh();
  };

  // Stage 3a: the core drives the POS screen's sums (its own switch).
  const setDrive = (on) => {
    try {
      if (on) localStorage.setItem(DRIVE_FLAG_KEY, '1');
      else localStorage.removeItem(DRIVE_FLAG_KEY);
      setStatus(on ? 'Drive switched on for this browser.' : 'Drive switched off for this browser.');
    } catch {
      setStatus('This browser does not allow saving the switch.');
    }
    refresh();
  };

  const onCopy = async () => {
    const text = reportText(data.stats, data.diffs, { appVersion: APP_VERSION, switchOn: data.on });
    try {
      await navigator.clipboard.writeText(text);
      setStatus('Report copied.');
    } catch {
      setStatus('Could not copy: the browser refused. The report is below; select and copy it by hand.');
      setData((d) => ({ ...d, shownText: text }));
    }
  };

  const onClear = () => {
    clearShadowRecord();
    setStatus('Counts and differences cleared.');
    refresh();
  };

  return (
    <div className="p-6 max-w-4xl mx-auto">
      <button onClick={() => navigate('/sync-diagnostics')} className="flex items-center gap-1.5 text-sm text-muted-foreground hover:text-ink-primary mb-4">
        <ArrowLeft size={14} /> Sync diagnostics
      </button>
      <div className="flex items-start justify-between gap-4 mb-4">
        <div>
          <h1 className="text-2xl font-black text-ink-primary tracking-tight">Rust core check</h1>
          <p className="text-sm text-muted-foreground mt-1">
            The Rust core works each bill out again and compares it with what the page shows. It changes nothing.
            Counts are for this browser only, since {s.since ? new Date(s.since).toLocaleString() : 'nothing counted yet'}.
          </p>
        </div>
        <div className="flex gap-2 shrink-0">
          <button onClick={refresh} className={btn}><RefreshCw size={14} /> Refresh</button>
          <button onClick={onCopy} className="flex items-center gap-2 px-3 py-2 rounded-pill bg-ink-primary text-white text-sm font-bold">
            <Copy size={14} /> Copy report
          </button>
        </div>
      </div>

      <div className="mb-4 px-4 py-2 rounded-lg border border-black/8 text-sm text-ink-primary flex items-center justify-between gap-3">
        <span>Check in this browser: <b>{data.on ? 'on' : 'off'}</b></span>
        <span className="flex gap-2">
          <button onClick={() => setSwitch(!data.on)} className={btn}>{data.on ? 'Turn off' : 'Turn on'}</button>
          <button onClick={onClear} className={btn}>Clear counts</button>
        </span>
      </div>

      <div className="mb-4 px-4 py-2 rounded-lg border border-black/8 text-sm text-ink-primary flex items-center justify-between gap-3">
        <span>Core drives the POS screen's sums in this browser: <b>{data.driveOn ? 'on' : 'off'}</b></span>
        <button onClick={() => setDrive(!data.driveOn)} className={btn}>{data.driveOn ? 'Turn off' : 'Turn on'}</button>
      </div>

      {status && <div className="mb-4 px-4 py-2 rounded-lg bg-canvas/60 text-sm text-ink-primary">{status}</div>}

      <div className="bg-white rounded-xl border border-black/8 p-4 mb-4" data-testid="drive-row">
        <h2 className="text-sm font-bold text-ink-primary mb-1">Drive (POS screen)</h2>
        <p className="text-sm tabular-nums">
          Driven by the core <b>{s.drive.driven}</b> · fell back to the web's figure <b>{s.drive.fellBack}</b>
        </p>
        {s.drive.reasons.length > 0 && (
          <ul className="mt-1 space-y-0.5 text-sm tabular-nums">
            {s.drive.reasons.map((r) => (
              <li key={r.reason}><b>{r.n}</b> {r.reason} <span className="text-muted-foreground">{r.label}</span></li>
            ))}
          </ul>
        )}
      </div>

      {s.unknownDifferences > 0 && (
        <div className="mb-4 px-4 py-2 rounded-lg bg-amber-50 border border-amber-200 text-sm text-amber-800">
          {s.unknownDifferences} difference{s.unknownDifferences === 1 ? '' : 's'} not of a known kind. See below.
        </div>
      )}

      <div className="bg-white rounded-xl border border-black/8 p-4 mb-4 overflow-x-auto">
        <table className="w-full text-sm tabular-nums">
          <thead>
            <tr className="text-left text-[11px] text-muted-foreground">
              <th className="py-1 pr-3">Place</th><th className="py-1 pr-3 text-right">Compared</th><th className="py-1 pr-3 text-right">Same</th>
              <th className="py-1 pr-3 text-right">Skipped</th><th className="py-1 pr-3 text-right">Different</th>
              <th className="py-1 pr-3 text-right">Core errors</th><th className="py-1 text-right">Failed</th>
            </tr>
          </thead>
          <tbody>
            {s.rows.map((r) => (
              <tr key={r.where} className="border-t border-black/5">
                <td className="py-1 pr-3 font-bold">{r.where}</td><td className="py-1 pr-3 text-right">{r.compared}</td>
                <td className="py-1 pr-3 text-right">{r.same}</td><td className={`py-1 pr-3 text-right ${r.skipped ? 'font-bold text-amber-800' : ''}`}>{r.skipped}</td>
                <td className="py-1 pr-3 text-right">{r.different}</td><td className="py-1 pr-3 text-right">{r.coreError}</td>
                <td className="py-1 text-right">{r.failed}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <div className="bg-white rounded-xl border border-black/8 p-4 mb-4">
        <h2 className="text-sm font-bold text-ink-primary mb-2">Differences by cause</h2>
        {s.classes.length === 0 ? <p className="text-sm text-muted-foreground">None.</p> : (
          <ul className="space-y-1 text-sm">
            {s.classes.map((c) => (
              <li key={c.cls}>
                <span className={`px-2 py-0.5 mr-2 rounded text-[10px] font-black tracking-widest border ${c.known ? 'bg-canvas/60 border-black/10' : 'bg-amber-50 text-amber-800 border-amber-200'}`}>
                  {c.known ? 'KNOWN' : 'NOT KNOWN'}
                </span>
                <b>{c.n}</b> {c.label} <span className="text-muted-foreground">({Object.entries(c.where).map(([w, n]) => `${w} ${n}`).join(', ')})</span>
              </li>
            ))}
          </ul>
        )}
      </div>

      <div className="bg-white rounded-xl border border-black/8 p-4 mb-4">
        <h2 className="text-sm font-bold text-ink-primary mb-2">Skipped, by reason</h2>
        {s.rows.every((r) => !r.skipReasons.length) ? <p className="text-sm text-muted-foreground">None.</p> : (
          <ul className="space-y-1 text-sm tabular-nums">
            {s.rows.flatMap((r) => r.skipReasons.map(([k, n]) => (
              <li key={`${r.where}:${k}`}><b>{r.where}</b>: {k} <b>{n}</b></li>
            )))}
          </ul>
        )}
      </div>

      <div className="bg-white rounded-xl border border-black/8 p-4">
        <h2 className="text-sm font-bold text-ink-primary mb-2">Last differences (newest first)</h2>
        {s.recent.length === 0 ? <p className="text-sm text-muted-foreground">None.</p> : (
          <ul className="space-y-2 text-[12px] tabular-nums">
            {s.recent.slice(0, 20).map((d, i) => (
              <li key={`${d.at}-${i}`} className="border-t border-black/5 pt-2">
                <div><b>{d.where || 'pos-screen'}</b> · {d.cls || 'unclassified'}{d.known ? ' (known)' : ''} · {d.at ? new Date(d.at).toLocaleString() : ''}</div>
                <div className="text-muted-foreground">
                  {(d.fields || []).map((k) => `${k}: page ${((d.web?.[k] ?? 0) / 100).toFixed(2)}, core ${((d.core?.[k] ?? 0) / 100).toFixed(2)}`).join(' · ')}
                </div>
              </li>
            ))}
          </ul>
        )}
      </div>

      {data.shownText && (
        <pre className="mt-4 px-3 py-2 rounded-lg bg-canvas/40 text-[11px] whitespace-pre-wrap">{data.shownText}</pre>
      )}
    </div>
  );
};

export default RustCoreDiagnostics;
