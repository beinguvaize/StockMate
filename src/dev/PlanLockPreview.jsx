/**
 * DEV-ONLY preview of the plan-ended lock: /planlock-preview.html served by
 * `npm run dev`. Not part of the build (vite builds index.html only) and
 * touches no database: the lock state, the shop and the payment calls are
 * MOCKED here, so the poster, the badges, the renew picker and the state
 * after paying can be looked at without a locked shop or a real payment.
 *
 *   ?view=poster      the poster over a locked dashboard (default)
 *   ?view=dashboard   a locked dashboard, poster closed
 *   ?view=pos         the real POS bill pane (BillPane), locked, poster closed
 *   ?view=picker      the renew picker (the real UpgradeDialog), last plan picked
 *   ?view=paid        the same, paid (mock checkout): the lock drops and the
 *                     "plan active" line shows
 *   ?role=owner|staff who is looking (default owner)
 *   ?plan=PRO|GROWTH  the last plan (default PRO)
 *   ?pay=off          online payment not open for this shop
 */
import React, { StrictMode, useEffect, useMemo, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { Receipt, ShoppingBag, Wallet, Package, Printer, HandCoins, Search } from 'lucide-react';
import '../index.css';
import { PlanLockContext } from '../context/planLockState';
import { OPEN } from '../context/planLockState';
import { TenantContext } from '../context/TenantContext';
import { AuthContext } from '../context/AuthContext';
import { gateAction, renewedText } from '../lib/planLock';
import RenewPoster, { RenewedPill } from '../components/planlock/RenewPoster';
import LockBadge, { Lockable } from '../components/planlock/LockBadge';
import { Button } from '../components/ui/button';
import UpgradeDialog from '../pages/settings/UpgradeDialog';
import BillPane from '../pages/sales/components/pos/BillPane';
import { computePosTotals, totalsRows, totalsNote } from '../pages/sales/lib/posTotals';
import { formatCurrency } from '../lib/utils';

const q = new URLSearchParams(window.location.search);
const role = q.get('role') === 'staff' ? 'staff' : 'owner';
const plan = (q.get('plan') || 'PRO').toUpperCase();
const view = q.get('view') || 'poster';
const SHOP = 'Demo Kirana Store';
const TENANT = { id: 'demo', name: SHOP, plan, plan_paid_until: '2026-12-14' };
const PAID_TENANT = { ...TENANT, plan_paid_until: '2027-12-17T12:00:00+05:30' };

// Sample bill (made-up items).
const CART = [
  { uid: 'a', productId: 'p1', name: 'Basmati rice 5 kg', price: 640, quantity: 1, taxRate: 5 },
  { uid: 'b', productId: 'p2', name: 'Sunflower oil 1 L', price: 165, quantity: 2, taxRate: 5 },
  { uid: 'c', productId: 'p3', name: 'Toor dal 1 kg', price: 148, quantity: 1, taxRate: 5 },
];
const ITEMS = ['Basmati rice 5 kg', 'Sunflower oil 1 L', 'Toor dal 1 kg', 'Sugar 1 kg', 'Tea 250 g', 'Atta 10 kg', 'Salt 1 kg', 'Soap bar'];

// Mock payment calls for the real UpgradeDialog (no network, no Razorpay).
function mockApi(onPaid) {
  return {
    onlinePaymentAvailable: async () => q.get('pay') !== 'off',
    getPlanQuote: async (key) => ({
      plan: key, kind: 'new',
      list_price_paise: key === 'GROWTH' ? 199900 : key === 'PRO' ? 299900 : 799900,
      amount_paise: key === 'GROWTH' ? 199900 : key === 'PRO' ? 299900 : 799900,
      valid_until: '2027-12-17',
    }),
    setPlanAfterPeriod: async () => {},
    startCheckout: async (key, opts) => {
      await opts?.refreshPlan?.();
      onPaid(key);
      return { status: 'paid', plan: key, periodEnd: '2027-12-17T12:00:00+05:30' };
    },
  };
}

function Dashboard({ guard }) {
  const quick = [
    { label: 'New sale', icon: Receipt, lock: true },
    { label: 'Add purchase', icon: ShoppingBag, lock: true },
    { label: 'Record expense', icon: Wallet, lock: true },
    { label: 'Add product', icon: Package, lock: true },
    { label: 'Collect payment', icon: HandCoins },
    { label: 'Print report', icon: Printer },
  ];
  return (
    <div className="mx-auto grid max-w-[1180px] gap-5 md:grid-cols-[220px_minmax(0,1fr)]">
      <nav className="hidden rounded-2xl border border-line bg-surface p-4 md:block">
        <p className="font-tight text-[15px] font-semibold text-ink">{SHOP}</p>
        <button type="button" onClick={guard(() => {})}
          className="relative mt-4 w-full m-press rounded-pill bg-amber px-5 py-3 font-tight text-[13.5px] font-semibold text-white">
          New sale<LockBadge />
        </button>
        {['Dashboard', 'Sales', 'Invoices', 'Purchases', 'Inventory', 'Clients', 'Reports'].map((n, i) => (
          <p key={n} className={`mt-1 rounded-xl px-3 py-2 text-[13.5px] ${i === 0 ? 'bg-tile font-semibold text-ink' : 'text-ink-2'}`}>{n}</p>
        ))}
      </nav>
      <main className="grid gap-5">
        <div className="rounded-2xl border border-line bg-surface p-5">
          <p className="text-[12px] font-semibold uppercase tracking-wide text-mute">Today</p>
          <div className="mt-3 grid grid-cols-2 gap-3 md:grid-cols-4">
            {[['Sales', 18450], ['Bills', 42], ['Collected', 15200], ['Due', 3250]].map(([k, v]) => (
              <div key={k} className="rounded-xl bg-tile p-3">
                <p className="text-[12px] text-mute">{k}</p>
                <p className="font-tight text-[20px] font-semibold text-ink tabular-nums">{k === 'Bills' ? v : formatCurrency(v)}</p>
              </div>
            ))}
          </div>
        </div>
        <div className="rounded-2xl border border-line bg-surface p-5">
          <p className="text-[12px] font-semibold uppercase tracking-wide text-mute">Quick actions</p>
          <div className="mt-3 flex flex-wrap gap-2.5">
            {quick.map(({ label, icon: Icon, lock }) => (
              lock
                ? <Lockable key={label}><Button variant="secondary" size="sm"><Icon aria-hidden="true" />{label}</Button></Lockable>
                : <Button key={label} variant="secondary" size="sm"><Icon aria-hidden="true" />{label}</Button>
            ))}
          </div>
          <p className="mt-3 text-[12.5px] text-mute">Reports, printing, sharing and collecting payments stay open.</p>
        </div>
      </main>
    </div>
  );
}

function Pos() {
  const t = computePosTotals(CART, { taxMode: 'EXCLUSIVE' });
  const rows = totalsRows(t, { taxMode: 'EXCLUSIVE' });
  const lineInfo = (l) => ({ key: l.uid, dispQty: l.quantity, dispUnit: 'pcs', dispPrice: l.price, altUnit: null, secondaryUnit: null, canToggleUnit: false, belowCost: false, cost: 0 });
  const noop = () => {};
  return (
    <div className="mx-auto grid max-w-[1180px] gap-4 md:grid-cols-[minmax(0,1fr)_380px]">
      <section className="hidden rounded-2xl border border-line bg-surface p-4 md:block">
        <div className="flex items-center gap-2 rounded-xl bg-tile px-3 py-2.5 text-[13px] text-mute"><Search size={15} aria-hidden="true" />Search items or scan</div>
        <div className="mt-3 grid grid-cols-3 gap-2.5">
          {ITEMS.map((n) => <div key={n} className="rounded-xl border border-line p-3 font-tight text-[13px] font-semibold text-ink">{n}</div>)}
        </div>
      </section>
      <div className="h-[640px] rounded-2xl border border-line bg-surface">
        <BillPane stage="items" cart={CART} lineInfo={lineInfo} selectedUid={null} onSelect={noop} onStep={noop} onQtyCommit={noop}
          onPrice={noop} onRemove={noop} onToggleUnit={noop} clientPicker={null} parked={[]} onResume={noop} onRemoveHeld={noop} onHold={noop}
          stores={[]} storeId={null} onStore={noop} tableLabel={null} onSendKOT={noop} unsentKOTCount={0} resto={false}
          serviceChargePct={0} onServiceCharge={noop} splitN={1} onSplit={noop} rows={rows} total={t.total} shownTotal={t.total}
          note={totalsNote('EXCLUSIVE')} discount="" onDiscount={noop} discountOpen={false} onDiscountOpen={noop} discountRef={null}
          showGst belowCostNames={[]} floorWarn={false} isOwner={role === 'owner'} onTakePayment={noop} canPay />
      </div>
    </div>
  );
}

function Preview() {
  const [locked, setLocked] = useState(true);
  const [open, setOpen] = useState(view === 'poster');
  const [renew, setRenew] = useState(view === 'picker' || view === 'paid' ? { preselect: plan } : null);
  const [tenant, setTenant] = useState(TENANT);
  const [pill, setPill] = useState(null);

  const value = useMemo(() => (locked ? {
    locked: true,
    openPoster: () => setOpen(true),
    guard: (fn) => gateAction(true, () => setOpen(true), fn),
    lock: { locked: true, planState: 'ENDED', endedOn: '2026-12-14', lastPlan: plan },
  } : { ...OPEN, lock: { locked: false } }), [locked]);

  const [api] = useState(() => mockApi(() => { setLocked(false); setRenew(null); setPill(renewedText(PAID_TENANT)); }));
  const tenantValue = { currentTenant: tenant, currentTenantId: tenant.id, reloadTenant: async () => setTenant(PAID_TENANT) };
  const [authValue] = useState(() => ({ currentUser: { email: '', roles: [role === 'owner' ? 'OWNER' : 'STAFF'] }, isOwner: role === 'owner' }));

  // ?view=paid: press the real Pay button once the price shows.
  useEffect(() => {
    if (view !== 'paid') return undefined;
    const id = setInterval(() => {
      const b = [...document.querySelectorAll('button')].find((x) => /^Pay ₹/.test(x.textContent || ''));
      if (b) { clearInterval(id); b.click(); }
    }, 100);
    return () => clearInterval(id);
  }, []);

  return (
    <TenantContext.Provider value={tenantValue}>
      <AuthContext.Provider value={authValue}>
        <PlanLockContext.Provider value={value}>
          <div className="min-h-screen bg-canvas p-4 font-inter md:p-6">
            {view === 'pos' ? <Pos /> : <Dashboard guard={value.guard} />}
          </div>
          {locked && (
            <RenewPoster open={open} onClose={() => setOpen(false)} owner={role === 'owner'}
              shopName={SHOP} endedOn="2026-12-14" lastPlan={plan} ownerName={role === 'staff' ? 'Shop Owner' : null} payOn={q.get('pay') !== 'off'}
              onRenew={() => { setOpen(false); setRenew({ preselect: plan }); }}
              onCompare={() => { setOpen(false); setRenew({ preselect: null }); }} />
          )}
          {renew && (
            <UpgradeDialog open renewing onClose={() => setRenew(null)} preselect={renew.preselect} api={api}
              title="Renew plan" reason={`Choose a plan for ${SHOP}. One payment a year. The price you see is the price you pay.`} />
          )}
          {pill && <RenewedPill text={pill} />}
        </PlanLockContext.Provider>
      </AuthContext.Provider>
    </TenantContext.Provider>
  );
}

createRoot(document.getElementById('root')).render(<StrictMode><Preview /></StrictMode>);
