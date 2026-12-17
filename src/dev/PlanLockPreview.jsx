/**
 * DEV-ONLY preview of the plan-ended lock: /planlock-preview.html served by
 * `npm run dev`. Not part of the build (vite builds index.html only) and
 * touches no database: the lock state is MOCKED here, so the poster and the
 * badges can be looked at without a locked shop.
 *
 *   ?role=owner|staff   who is looking (default owner)
 *   ?open=0             start with the poster closed
 *   ?plan=PRO|GROWTH    the last plan (default PRO)
 */
import React, { StrictMode, useMemo, useState } from 'react';
import { createRoot } from 'react-dom/client';
import '../index.css';
import { PlanLockContext } from '../context/planLockState';
import { gateAction } from '../lib/planLock';
import RenewPoster from '../components/planlock/RenewPoster';
import LockBadge, { Lockable } from '../components/planlock/LockBadge';
import { Button } from '../components/ui/button';

const q = new URLSearchParams(window.location.search);
const role = q.get('role') === 'staff' ? 'staff' : 'owner';
const plan = (q.get('plan') || 'PRO').toUpperCase();

function Preview() {
  const [open, setOpen] = useState(q.get('open') !== '0');
  const [log, setLog] = useState('');
  const value = useMemo(() => ({
    locked: true,
    openPoster: () => setOpen(true),
    guard: (fn) => gateAction(true, () => setOpen(true), fn),
    lock: { locked: true, planState: 'ENDED', endedOn: '2026-12-14', lastPlan: plan },
  }), []);
  return (
    <PlanLockContext.Provider value={value}>
      <div className="min-h-screen bg-canvas p-6 font-inter">
        <div className="mx-auto max-w-[1100px] rounded-2xl border border-line bg-surface p-6">
          <p className="text-[12px] font-semibold uppercase tracking-wide text-mute">Dev preview · mocked lock · {role}</p>
          <h1 className="mt-1 font-tight text-[22px] font-semibold text-ink">Dashboard</h1>
          <div className="mt-5 flex flex-wrap items-center gap-3">
            <button type="button" onClick={value.guard(() => setLog('New sale ran'))}
              className="relative m-press px-5 py-3 rounded-pill bg-amber text-white font-tight text-[13.5px] font-semibold">
              New sale<LockBadge />
            </button>
            <Lockable><Button variant="secondary" size="sm" onClick={() => setLog('Add purchase ran')}>Add purchase</Button></Lockable>
            <Lockable><Button variant="secondary" size="sm" onClick={() => setLog('Record expense ran')}>Record expense</Button></Lockable>
            <Lockable><Button size="sm" onClick={() => setLog('Add product ran')}>Add product</Button></Lockable>
            <Button variant="secondary" size="sm" onClick={() => setLog('Collect payment opened (open while locked)')}>Collect payment</Button>
            <Button variant="secondary" size="sm" onClick={() => setLog('Print opened (open while locked)')}>Print</Button>
          </div>
          <p className="mt-4 text-[13px] text-ink-2" role="status">{log || 'Click an action.'}</p>
        </div>
      </div>
      <RenewPoster open={open} onClose={() => setOpen(false)} owner={role === 'owner'}
        shopName="Demo Kirana Store" endedOn="2026-12-14" lastPlan={plan} ownerName={role === 'staff' ? 'Shop Owner' : null}
        onRenew={() => { setOpen(false); setLog('Renew now: the plan picker opens with ' + plan + ' picked'); }}
        onCompare={() => { setOpen(false); setLog('Compare all plans: the plan picker opens'); }} />
    </PlanLockContext.Provider>
  );
}

createRoot(document.getElementById('root')).render(<StrictMode><Preview /></StrictMode>);
