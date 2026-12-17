/**
 * DEV-ONLY: the real POS bill pane (BillPane) with NO plan-lock provider, so
 * the lock is off. It imports nothing from the lock, so the same file runs on
 * main too: open /planlock-off-preview.html on this branch and on main and the
 * two must look the same (the lock changes nothing while it is off).
 * Sample items are made up. Not part of the build.
 */
import React, { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import '../index.css';
import BillPane from '../pages/sales/components/pos/BillPane';
import { computePosTotals, totalsRows, totalsNote } from '../pages/sales/lib/posTotals';

const CART = [
  { uid: 'a', productId: 'p1', name: 'Basmati rice 5 kg', price: 640, quantity: 1, taxRate: 5 },
  { uid: 'b', productId: 'p2', name: 'Sunflower oil 1 L', price: 165, quantity: 2, taxRate: 5 },
  { uid: 'c', productId: 'p3', name: 'Toor dal 1 kg', price: 148, quantity: 1, taxRate: 5 },
];

function Off() {
  const t = computePosTotals(CART, { taxMode: 'EXCLUSIVE' });
  const lineInfo = (l) => ({ key: l.uid, dispQty: l.quantity, dispUnit: 'pcs', dispPrice: l.price, altUnit: null, secondaryUnit: null, canToggleUnit: false, belowCost: false, cost: 0 });
  const noop = () => {};
  return (
    <div className="min-h-screen bg-canvas p-4 font-inter">
      <div className="mx-auto h-[640px] max-w-[380px] rounded-2xl border border-line bg-surface">
        <BillPane stage="items" cart={CART} lineInfo={lineInfo} selectedUid={null} onSelect={noop} onStep={noop} onQtyCommit={noop}
          onPrice={noop} onRemove={noop} onToggleUnit={noop} clientPicker={null} parked={[]} onResume={noop} onRemoveHeld={noop} onHold={noop}
          stores={[]} storeId={null} onStore={noop} tableLabel={null} onSendKOT={noop} unsentKOTCount={0} resto={false}
          serviceChargePct={0} onServiceCharge={noop} splitN={1} onSplit={noop} rows={totalsRows(t, { taxMode: 'EXCLUSIVE' })} total={t.total} shownTotal={t.total}
          note={totalsNote('EXCLUSIVE')} discount="" onDiscount={noop} discountOpen={false} onDiscountOpen={noop} discountRef={null}
          showGst belowCostNames={[]} floorWarn={false} isOwner onTakePayment={noop} canPay />
      </div>
    </div>
  );
}

createRoot(document.getElementById('root')).render(<StrictMode><Off /></StrictMode>);
