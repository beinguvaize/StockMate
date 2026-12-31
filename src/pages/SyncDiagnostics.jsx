/**
 * SyncDiagnostics — desktop, and web shops with local-first saving on.
 *
 * Lists every job currently in the IndexedDB outbox with its last error,
 * lets the operator manually retry, replay one-by-one, or export the queue
 * as a JSON file so an admin can replay server-side. Mirrors the mobile
 * Sync Diagnostics screen so support flows are the same on both surfaces.
 */
import React, { useEffect, useState, useCallback } from 'react';
import { useNavigate } from 'react-router-dom';
import { RefreshCw, Download, ArrowLeft, AlertTriangle, CheckCircle2, Loader2, Play } from 'lucide-react';
import { allOps, removeOp, resetFailed, getActiveOwner, opBelongsTo, summariseOps } from '../lib/offline/outbox.js';
import { syncNow, mustMatchRow, rowsToCome } from '../lib/offline/syncEngine.js';
import { getRecords } from '../lib/offline/cache.js';
import { aboutOp } from '../lib/refusedPayments';
import { supabase } from '../lib/supabase';
import { localFirstEnabled } from '../lib/offline/mode.js';

const isElectron = () => {
  if (typeof navigator === 'undefined') return false;
  return /Electron/i.test(navigator.userAgent) || !!window?.electron;
};

const statusStyle = (s) => {
  switch (s) {
    case 'FAILED':     return 'bg-red-50 text-red-700 border-red-200';
    case 'PROCESSING': return 'bg-orange-50 text-orange-700 border-orange-200';
    case 'PENDING':
    default:           return 'bg-accent-signature/10 text-accent-signature-hover border-accent-signature/25';
  }
};

const SyncDiagnostics = () => {
  const navigate = useNavigate();
  const [jobs, setJobs]       = useState([]);
  const [busy, setBusy]       = useState(false);
  const [status, setStatus]   = useState(null);
  const [replaying, setReplaying] = useState({}); // opId -> bool

  // Whether the browser has promised not to evict this computer's storage
  // (navigator.storage.persist(), asked once at startup in OfflineContext).
  // null = cannot tell on this runtime.
  const [persisted, setPersisted] = useState(null);
  useEffect(() => {
    let off = false;
    (async () => {
      try {
        const v = await navigator.storage?.persisted?.();
        if (!off) setPersisted(typeof v === 'boolean' ? v : null);
      } catch (err) {
        console.warn('[SyncDiagnostics] storage.persisted() failed:', err);
      }
    })();
    return () => { off = true; };
  }, []);

  // This device's copy, to say which invoice and customer a job is about.
  const [known, setKnown] = useState({});
  const refresh = useCallback(async () => {
    const all = await allOps();
    setJobs(all);
    if (!all.length) return;
    const [invoices, sales, clients] = await Promise.all(['invoices', 'sales', 'clients'].map(getRecords));
    setKnown({ invoices, sales, clients });
  }, []);

  useEffect(() => { refresh(); }, [refresh]);
  // Ops kept for another shop (or one that cannot be told) are never sent
  // under this login: counted on their own, and Replay is refused for them.
  const owner = getActiveOwner();
  const counts = summariseOps(jobs, owner);
  const mineJobs = jobs.filter((j) => opBelongsTo(j, owner));
  const failedJobs = mineJobs.filter((j) => j.status === 'FAILED');
  const failedBills = failedJobs.filter((j) => j.table === 'process_sale').length;

  // A web shop with local-first saving on has an outbox too, and this page is
  // the one place that shows why the server refused a waiting bill.
  if (!(isElectron() || localFirstEnabled())) {
    return (
      <div className="p-10">
        <p className="text-sm text-ink-secondary">Sync Diagnostics is for the desktop app and shops that save bills on the device.</p>
      </div>
    );
  }

  const onRetryAll = async () => {
    setBusy(true); setStatus(null);
    try {
      const reset = await resetFailed();
      const ts = await syncNow();
      setStatus(`Retried ${reset} failed job${reset === 1 ? '' : 's'}. Sync ${ts ? 'completed' : 'skipped'}.`);
      await refresh();
    } catch (err) {
      setStatus(`Retry error: ${err.message || err}`);
    } finally {
      setBusy(false);
    }
  };

  const onExport = () => {
    const payload = {
      exported_at: new Date().toISOString(),
      count: jobs.length,
      jobs,
    };
    const blob = new Blob([JSON.stringify(payload, null, 2)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `sync_queue_${Date.now()}.json`;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
    setStatus(`Exported ${jobs.length} job${jobs.length === 1 ? '' : 's'}.`);
  };

  // Replay a single job directly against supabase, bypassing the sync engine.
  // Used when a job is stuck and the operator wants to confirm what the server
  // says. On success the op is removed from the outbox.
  const onReplay = async (op) => {
    if (!opBelongsTo(op, getActiveOwner())) {
      setStatus(`Job ${op.opId.slice(0, 8)} belongs to another shop. It is kept and is sent only when that shop signs in.`);
      return;
    }
    setReplaying((m) => ({ ...m, [op.opId]: true }));
    try {
      let res;
      if (op.type === 'rpc') {
        res = await supabase.rpc(op.table, op.payload);
      } else if (op.type === 'insert') {
        res = await supabase.from(op.table).insert(op.payload);
      } else if (op.type === 'update') {
        res = await supabase.from(op.table).update(op.payload).eq('id', op.payload.id).select('id');
        if (!res.error && !res.data?.length && mustMatchRow(op, rowsToCome(await allOps()))) throw new Error('There is no matching record on the server yet. The job is kept.');
      } else if (op.type === 'delete') {
        res = await supabase.from(op.table).update({ deleted_at: new Date().toISOString() }).eq('id', op.payload.id);
      }
      if (res?.error) throw res.error;
      await removeOp(op.opId);
      setStatus(`Job ${op.opId.slice(0, 8)} replayed OK and removed.`);
      await refresh();
    } catch (err) {
      setStatus(`Replay error for ${op.opId.slice(0, 8)}: ${err.message || err}`);
    } finally {
      setReplaying((m) => ({ ...m, [op.opId]: false }));
    }
  };

  return (
    <div className="p-6 md:p-10 max-w-5xl mx-auto">
      <button onClick={() => navigate(-1)}
        className="flex items-center gap-2 text-sm text-ink-secondary mb-6 hover:text-ink-primary">
        <ArrowLeft size={16} /> Back
      </button>

      <div className="flex items-center justify-between mb-6">
        <div>
          <h1 className="text-2xl font-black text-ink-primary tracking-tight">Sync Diagnostics</h1>
          <p className="text-sm text-muted-foreground mt-1">
            {jobs.length} job{jobs.length === 1 ? '' : 's'} in the outbox.
            Retry, replay individual jobs, or export the queue.
          </p>
        </div>
        <div className="flex gap-2">
          <button onClick={refresh} disabled={busy}
            className="px-3 py-2 rounded-pill border border-black/10 text-sm font-bold hover:bg-canvas/40 disabled:opacity-40">
            Refresh
          </button>
          <button onClick={onExport} disabled={!jobs.length}
            className="flex items-center gap-2 px-3 py-2 rounded-pill border border-black/10 text-sm font-bold hover:bg-canvas/40 disabled:opacity-40">
            <Download size={14} /> Export JSON
          </button>
          <button onClick={onRetryAll} disabled={busy || !jobs.length}
            className="flex items-center gap-2 px-3 py-2 rounded-pill bg-ink-primary text-white text-sm font-bold disabled:opacity-40">
            {busy ? <Loader2 size={14} className="animate-spin" /> : <RefreshCw size={14} />}
            Retry All
          </button>
        </div>
      </div>

      <div className="mb-4 px-4 py-2 rounded-lg border border-black/8 text-sm text-ink-primary">
        Storage on this computer:{' '}
        {persisted === true
          ? <b>kept (persistent). The browser will not clear it to free space.</b>
          : persisted === false
            ? <b className="text-red-700">not persistent. The browser may clear it when the disk is low, including bills not sent yet.</b>
            : <b>unknown on this computer.</b>}
      </div>

      {counts.otherShop > 0 && (
        <div className="mb-4 px-4 py-2 rounded-lg bg-amber-50 border border-amber-200 text-sm text-amber-800">
          Kept for another shop: <b>{counts.otherShop}</b>
          {counts.otherShopBills > 0 && <> ({counts.otherShopBills} bill{counts.otherShopBills === 1 ? '' : 's'})</>}.
          {' '}{counts.otherShop === 1 ? 'It is' : 'They are'} not sent under this shop's sign-in and will be sent when that shop signs in again.
          {' '}This shop's own: <b>{counts.mine}</b>.
        </div>
      )}

      {failedJobs.length > 0 && (
        <div className="mb-4 px-4 py-2 rounded-lg bg-red-50 border border-red-200 text-sm text-red-700">
          {failedBills > 0 && <>{failedBills} bill{failedBills === 1 ? '' : 's'} </>}
          {failedBills > 0 && failedJobs.length > failedBills && <>and {failedJobs.length - failedBills} other change{failedJobs.length - failedBills === 1 ? '' : 's'} </>}
          {failedBills === 0 && <>{failedJobs.length} change{failedJobs.length === 1 ? '' : 's'} </>}
          could not be sent: the server refused {failedJobs.length === 1 ? 'it' : 'them'} (reason below).
          {' '}{failedJobs.length === 1 ? 'It stays' : 'They stay'} on this computer until sent. Fix the reason and press Retry All, or Export JSON for support.
        </div>
      )}

      {status && (
        <div className="mb-4 px-4 py-2 rounded-lg bg-canvas/60 text-sm text-ink-primary">
          {status}
        </div>
      )}

      {jobs.length === 0 ? (
        <div className="bg-white rounded-2xl border border-black/5 p-12 text-center">
          <CheckCircle2 size={40} className="mx-auto text-emerald-500 mb-3" />
          <p className="text-sm font-bold text-ink-primary">Outbox is empty</p>
          <p className="text-xs text-muted-foreground mt-1">All writes have been synced to Supabase.</p>
        </div>
      ) : (
        <div className="space-y-2">
          {jobs.map((op) => {
            const s = op.status || 'PENDING';
            const otherShop = !opBelongsTo(op, owner);
            const about = aboutOp(op, otherShop ? {} : known);
            return (
              <div key={op.opId} className="bg-white rounded-xl border border-black/8 p-4">
                <div className="flex items-center justify-between mb-2">
                  <div className="flex items-center gap-3">
                    <span className={`px-2 py-0.5 rounded text-[10px] font-black tracking-widest border ${statusStyle(s)}`}>
                      {s}
                    </span>
                    {otherShop && (
                      <span className="px-2 py-0.5 rounded text-[10px] font-black tracking-widest border bg-amber-50 text-amber-800 border-amber-200">
                        OTHER SHOP
                      </span>
                    )}
                    <span className="text-xs tabular-nums text-muted-foreground">#{op.opId.slice(0, 8)}</span>
                    <span className="text-xs text-muted-foreground">
                      {op.attempts || 0} attempt{op.attempts === 1 ? '' : 's'}
                    </span>
                  </div>
                  <button onClick={() => onReplay(op)} disabled={!!replaying[op.opId] || otherShop}
                    title={otherShop ? 'Belongs to another shop: sent when that shop signs in' : undefined}
                    className="flex items-center gap-1.5 px-2 py-1 rounded text-[11px] font-bold border border-black/10 hover:bg-canvas/40 disabled:opacity-40">
                    {replaying[op.opId] ? <Loader2 size={12} className="animate-spin" /> : <Play size={12} />}
                    Replay
                  </button>
                </div>

                <div className="text-sm font-bold text-ink-primary">
                  {op.type === 'rpc' ? `RPC: ${op.table}` : `${op.type.toUpperCase()} ${op.table}`}
                </div>
                {(about.number || about.customer) && (
                  <div className="text-[12px] text-ink-primary mt-0.5">
                    {[about.number && `Invoice ${about.number}`, about.customer].filter(Boolean).join(' · ')}
                  </div>
                )}
                <div className="text-[11px] text-muted-foreground mt-1">
                  Created {op.createdAt ? new Date(op.createdAt).toLocaleString() : 'unknown'}
                  {op.lastAttemptAt && <> · Last attempt {new Date(op.lastAttemptAt).toLocaleString()}</>}
                </div>

                {op.lastError && (
                  <div className="mt-2 px-3 py-2 rounded-lg bg-red-50 border border-red-200">
                    <div className="flex items-start gap-2">
                      <AlertTriangle size={13} className="text-red-500 mt-0.5 shrink-0" />
                      <div className="text-[11px] tabular-nums text-red-700 break-all">
                        {op.lastCode && <b>SYNC-03 · {op.lastCode} · </b>}
                        {op.lastError}
                      </div>
                    </div>
                  </div>
                )}

                <details className="mt-2">
                  <summary className="text-[11px] text-muted-foreground cursor-pointer hover:text-ink-primary">
                    payload
                  </summary>
                  <pre className="mt-2 px-3 py-2 rounded-lg bg-canvas/40 text-[10px] tabular-nums text-ink-secondary overflow-x-auto">
                    {JSON.stringify(op.payload, null, 2)}
                  </pre>
                </details>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
};

export default SyncDiagnostics;
