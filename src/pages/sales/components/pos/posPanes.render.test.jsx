import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import BillPane from './BillPane';
import ItemPane from './ItemPane';
import PaymentPane from './PaymentPane';
import SavedPane from './SavedPane';
import SaveFailedCard from './SaveFailedCard';
import { computePosTotals, totalsRows, totalsNote } from '../../lib/posTotals';
import { checkoutMoney } from '../../lib/checkoutMoney';
import { owedAfterBill, resolvePaid, amountChips } from '../../lib/posPayment';
import { posSaveFailure } from '../../lib/posSaveFailure';
import { formatCurrency } from '../../../../lib/utils';

/**
 * The register's main states, rendered: the bill with GST rows and without,
 * the item list, the payment step's owed figure, the save-failed card and the
 * saved step online and offline. Figures come from the same helpers the
 * register uses, so these also pin that the panel shows what the save sends.
 */

// The drawing's bill: INCLUSIVE prices, 1,389.00 with 92.11 GST inside.
const CART = [
  { uid: 'a', productId: 'a', name: 'Atta 5 kg', price: 285, quantity: 2, taxRate: 5 },
  { uid: 'b', productId: 'b', name: 'Sunflower Oil 1 L', price: 155, quantity: 3, taxRate: 5 },
  { uid: 'c', productId: 'c', name: 'Salt 1 kg', price: 28, quantity: 2, taxRate: 0 },
  { uid: 'd', productId: 'd', name: 'Butter 100 g', price: 58, quantity: 1, taxRate: 12 },
  { uid: 'e', productId: 'e', name: 'Detergent 1 kg', price: 140, quantity: 1, taxRate: 18 },
  { uid: 'f', productId: 'f', name: 'Biscuits 250 g', price: 25, quantity: 4, taxRate: 18 },
];

const lineInfo = (item) => ({
  key: item.uid, dispQty: item.quantity, dispUnit: 'PCS', dispPrice: item.price,
  altUnit: null, secondaryUnit: null, canToggleUnit: false, belowCost: false, cost: 0,
});

const bill = (over = {}) => {
  const taxMode = over.taxMode || 'INCLUSIVE';
  const t = computePosTotals(over.cart || CART, { taxMode });
  return renderToStaticMarkup(
    <BillPane
      stage="items" cart={over.cart || CART} lineInfo={lineInfo} selectedUid={null}
      onSelect={() => {}} onStep={() => {}} onQtyCommit={() => {}} onPrice={() => {}} onRemove={() => {}} onToggleUnit={() => {}}
      clientPicker={null} parked={[]} onResume={() => {}} onRemoveHeld={() => {}} onHold={() => {}}
      stores={[]} storeId={null} onStore={() => {}} tableLabel={null} onSendKOT={() => {}} unsentKOTCount={0}
      resto={false} serviceChargePct={0} onServiceCharge={() => {}} splitN={1} onSplit={() => {}}
      rows={totalsRows(t, { taxMode, interstate: !!over.interstate })} total={t.total} note={totalsNote(taxMode)}
      discount="" onDiscount={() => {}} discountOpen={false} onDiscountOpen={() => {}} discountRef={null}
      showGst={taxMode !== 'NONE'} belowCostNames={[]} floorWarn={false} isOwner={false}
      onTakePayment={() => {}} canPay
      {...over.props}
    />,
  );
};

describe('the bill (right pane)', () => {
  it('GST shop: Taxable value, CGST, SGST and the total the save sends', () => {
    const html = bill();
    expect(html).toContain('Taxable value');
    expect(html).toContain('CGST');
    expect(html).toContain('SGST');
    expect(html).not.toContain('IGST');
    expect(html).toContain(formatCurrency(1296.89));
    expect(html).toContain(formatCurrency(46.06));
    expect(html).toContain(formatCurrency(46.05));
    expect(html).toContain(formatCurrency(1389));
    expect(html).toContain('Take payment');
    expect(html).toContain('F10');
    expect(html).toContain('% GST');
    expect(html).toContain('Add'); // discount sits behind "Add"
  });

  it('other-state client: one IGST row instead of CGST and SGST', () => {
    const html = bill({ interstate: true });
    expect(html).toContain('IGST');
    expect(html).not.toContain('CGST');
  });

  it('NONE shop: no tax rows and no GST on the lines', () => {
    const html = bill({ taxMode: 'NONE' });
    expect(html).not.toContain('Taxable value');
    expect(html).not.toContain('CGST');
    expect(html).not.toContain('% GST');
    expect(html).toContain('does not charge GST');
  });

  it('payment step: the bill stays, read only', () => {
    const html = bill({ props: { stage: 'payment' } });
    expect(html).toContain('The bill stays in view');
    expect(html).not.toContain('Take payment');
    expect(html).toContain('× 2');
  });

  it('empty: scan or type to start', () => {
    expect(bill({ cart: [] })).toContain('Scan a barcode or type to search');
    expect(bill({ cart: [], props: { stage: 'saved' } })).toContain('Next bill is ready');
  });
});

const items = (over = {}) => renderToStaticMarkup(
  <ItemPane
    searchRef={null} searchTerm="" onSearchChange={() => {}} onSearchKeyDown={() => {}}
    canCameraScan={false} onCameraScan={() => {}}
    categories={['Dal', 'Dairy']} categoryFilter="ALL" onCategory={() => {}}
    items={[
      { id: 'p1', name: 'Atta 5 kg', sellingPrice: 285, taxRate: 5, stock: 24 },
      { id: 'p2', name: 'Toor Dal 1 kg', sellingPrice: 165, taxRate: 0, stock: 0 },
      { id: 'p3', name: 'Butter 100 g', sellingPrice: 58, taxRate: 12, stock: 4 },
    ]}
    totalItems={3} stockOf={(p) => p.stock} lowOf={(p, s) => s <= 5} cartQtyOf={() => 0}
    flagsOf={() => ({})} qtyText={(p, n) => String(n)} topSellers={[]} showTopSellers={false}
    onAdd={() => {}} cursor={0} cursorLive showGst {...over}
  />,
);

describe('the item list (left pane)', () => {
  it('dense rows with stock, GST and price; out of stock and low stock marked', () => {
    const html = items();
    expect(html).toContain('In stock');
    expect(html).toContain('>GST<');
    expect(html).toContain('Out of stock');
    expect(html).toContain('4 left');
    expect(html).toContain('All items · 3');
    expect(html).toContain('F2');
    expect(html).toContain('Enter'); // the cursor row says Enter adds it
  });

  it('NONE shop: no GST column', () => {
    expect(items({ showGst: false })).not.toContain('>GST<');
  });
});

const payment = (over = {}) => {
  const total = 1389;
  const owes = 2350;
  const amount = over.amount ?? '500';
  const method = over.method || 'CREDIT';
  const paid = resolvePaid(amount, total, method === 'CREDIT').paid;
  return renderToStaticMarkup(
    <PaymentPane
      clientName="Client A" itemCount={6}
      money={checkoutMoney(total, amount, method, formatCurrency, owes)}
      owes={owes} owedAfter={owedAfterBill(owes, total, paid)} showOwes
      tiles={[{ type: 'CASH', key: 1 }, { type: 'UPI', key: 2 }, { type: 'CARD', key: 3 }, { type: 'CREDIT', key: 4, hint: 'Rest on account' }]}
      method={method} onMethod={() => {}} subAccounts={null} paymentAccountId={null} onSubAccount={() => {}}
      amount={amount} onAmount={() => {}} amountRef={null}
      chips={amountChips(total, { credit: method === 'CREDIT', hasClient: true })} onBack={() => {}}
      fulfillmentType="PICKUP" onFulfillment={() => {}} deliveryDetails={{}} setDeliveryDetails={() => {}} client={null}
      serialLines={[]} lineImeis={{}} setImei={() => {}} unitOf={() => 'PCS'}
      accounts={[]} businessProfile={null} total={total}
      saveLabel="Save bill · ₹889.00 to account" onSave={() => {}} saveStatus="idle" saving={false}
      failure={over.failure || null} failureRef={over.failureRef || ''} onCheckHistory={() => {}}
    />,
  );
};

describe('the payment step (left pane)', () => {
  it('"After this bill" is owes + (bill - paid now), not owes + bill', () => {
    const html = payment();
    expect(html).toContain(formatCurrency(3239));
    expect(html).not.toContain(formatCurrency(3739));
  });

  it('method tiles carry Alt keys; amount chips include Nothing now for a client', () => {
    const html = payment();
    expect(html).toContain('Alt 1');
    expect(html).toContain('Alt 4');
    expect(html).toContain('>Credit<');
    expect(html).not.toContain('Client credit');
    expect(html).toContain('Nothing now');
    // The credit hint is the phone's words (add_sale_screen.dart).
    expect(html).toContain('placeholder="Optional. Rest goes on credit"');
    expect(payment({ method: 'CASH' })).toContain('placeholder="Paid in full"');
    expect(html).toContain(formatCurrency(500));
    expect(html).toContain(formatCurrency(1000));
    expect(html).toContain('Save bill');
  });

  it('a dropped connection shows the card: "May have saved", never "Not saved"', () => {
    const failure = posSaveFailure({ error: { message: 'Failed to fetch' }, unconfirmed: true });
    const html = payment({ failure, failureRef: 'K7P2Q9XM' });
    expect(html).toContain('May have saved');
    expect(html).not.toContain('Not saved');
    expect(html).toContain('Check Sales history');
    expect(html).toContain('Try again');
    expect(html).toContain('K7P2Q9XM');
    expect(html).toContain(failure.code);
    expect(html).not.toContain('data-testid="pos-save"'); // the card replaces the save button
  });
});

describe('the save-failed card', () => {
  it('a refusal says Not saved and the rule, with Back to bill', () => {
    const failure = posSaveFailure({ error: { message: 'CREDIT_LIMIT_EXCEEDED: Client A is over the limit' } });
    const html = renderToStaticMarkup(<SaveFailedCard failure={failure} reference="ABCDEFGH" onRetry={() => {}} onBack={() => {}} />);
    expect(html).toContain('Credit limit reached');
    expect(html).toContain('Client A is over the limit');
    expect(html).toContain('Back to bill');
    expect(html).not.toContain('CREDIT_LIMIT_EXCEEDED');
  });
});

const SAVED = {
  id: 'SAL-1A2B-7KQ4M2', at: '2026-12-08T05:54:00Z', total: 1389, paid: 500, change: 0,
  method: 'CASH', clientName: 'Client A', offline: false,
  prompt: { clientId: 'c1', clientName: 'Client A', outstanding: 2350, excess: 0, owesNow: 3239, paymentMethod: 'CASH' },
};

describe('the saved step (left pane)', () => {
  it('Bill saved: summary, Print receipt Ctrl P, New sale Enter, collect row', () => {
    const html = renderToStaticMarkup(<SavedPane saved={SAVED} onPrint={() => {}} onNewSale={() => {}} onMakeInvoice={() => {}} onOpenHistory={() => {}} onCollect={() => {}} canCollect />);
    expect(html).toContain('>Bill saved<');
    expect(html).toContain('Print receipt');
    expect(html).toContain('Ctrl P');
    expect(html).toContain('New sale');
    expect(html).toContain('Make GST invoice');
    expect(html).toContain('Open in History');
    expect(html).toContain('On Client A&#x27;s account');
    expect(html).toContain(formatCurrency(889));
    expect(html).toContain(`now owes ${formatCurrency(3239)}`);
    expect(html).toContain('Collect payment');
  });

  it('offline: Bill saved on this computer, sends when the internet is back', () => {
    const html = renderToStaticMarkup(<SavedPane saved={{ ...SAVED, offline: true, prompt: null }} onPrint={() => {}} onNewSale={() => {}} />);
    expect(html).toContain('Bill saved on this computer');
    expect(html).toContain('Sends when the internet is back');
    expect(html).not.toContain('Make GST invoice');
  });
  it('carries its own way to report a problem (the floating button is held off the register)', () => {
    expect(items()).toContain('Report a problem');
  });
});
