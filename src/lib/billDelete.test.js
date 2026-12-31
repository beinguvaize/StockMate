import { describe, it, expect } from 'vitest';
import {
  autoInvoiceId, gstInvoiceOf, irnInvoiceOf, hasIrn, billTargetFor, billBlocks, billDeleteEffect, ownMoney, REASONS, refusalCode,
} from './billDelete';
import { purchaseDeleteFacts, PURCHASE_REASONS } from './purchaseDelete';

/**
 * Edit / delete of bills and purchase bills: the rules the screens use to
 * offer, hold and explain, matching what delete_sale / delete_purchase
 * (20270134, 20270136) refuse on the server.
 */

const credit = { id: 'SAL-A1', shopId: 'C1', paymentMethod: 'CREDIT', paymentStatus: 'UNPAID', totalAmount: 6000, paidAmount: 0,
  items: [{ productId: 'P1', quantity: 4 }, { productId: 'P2', quantity: 5 }, { productId: 'P1', quantity: 5 }] };
const upi = { id: 'SAL-B2', shopId: 'C1', paymentMethod: 'UPI', paymentStatus: 'PAID', totalAmount: 1200, paidAmount: 1200, items: [{ productId: 'P3', quantity: 3 }] };
const autoInv = { id: autoInvoiceId('SAL-A1'), sale_id: 'SAL-A1', client_id: 'C1', invoice_number: 'INV/2026-27/0007' };
const gstInv = { id: 'INV-INV-2026-27-0142', sale_id: 'SAL-G1', client_id: 'C1', invoice_number: 'INV/2026-27/0142', client_gstin: '29ABCDE1234F1Z5' };
const gstSale = { id: 'SAL-G1', shopId: 'C1', paymentMethod: 'CASH', totalAmount: 4000, paidAmount: 4000, invoice_id: gstInv.id };

describe('which bill a statement row is', () => {
  const sales = [credit, upi, gstSale];
  const invoices = [autoInv, gstInv, { id: 'INV-X9', invoice_number: 'INV/2026-27/0200', client_id: 'C1' }];

  it('a credit bill shown by its automatic INV- invoice is the bill itself: Open / Edit / Delete bill', () => {
    const t = billTargetFor({ id: autoInv.id, type: 'INVOICE' }, { sales, invoices });
    expect(t.kind).toBe('sale');
    expect(t.sale.id).toBe('SAL-A1');
  });

  it('a counter sale row (<id>-cash-debit) and a credit sale row both resolve to the sale', () => {
    expect(billTargetFor({ id: 'SAL-B2-cash-debit', type: 'SALE' }, { sales, invoices }).sale.id).toBe('SAL-B2');
    expect(billTargetFor({ id: 'SAL-A1', type: 'SALE' }, { sales, invoices }).kind).toBe('sale');
  });

  it('a GST invoice is Open only, held with the plain reason (W2)', () => {
    const t = billTargetFor({ id: gstInv.id, type: 'INVOICE' }, { sales, invoices });
    expect(t.kind).toBe('invoice');
    expect(t.reason).toBe(REASONS.gst(gstInv));
    expect(t.reason).toContain('INV/2026-27/0142 is a GST invoice');
    expect(t.reason).toContain('credit note');
  });

  it('a GST invoice with an IRN says that no e-invoice was made on the portal, and stays blocked', () => {
    const t = billTargetFor({ id: gstInv.id, type: 'INVOICE' }, { sales, invoices: [{ ...gstInv, irn: 'abc' }] });
    expect(t.kind).toBe('invoice');
    expect(t.reason).toContain('is also marked for an e-invoice (IRN). E-invoicing is not available yet: no e-invoice was made on the GST portal.');
    expect(t.reason).not.toMatch(/within 24 hours|e-invoice number/);
  });

  it('an invoice made on the Invoices page (no sale) is held: nothing on the server deletes it', () => {
    const t = billTargetFor({ id: 'INV-X9', type: 'INVOICE' }, { sales, invoices });
    expect(t.kind).toBe('invoice');
    expect(t.reason).toContain('made on the Invoices page');
  });

  it('payments, returns and deleted bills get no bill menu', () => {
    expect(billTargetFor({ id: 'p1', type: 'PAYMENT' }, { sales, invoices })).toBeNull();
    expect(billTargetFor({ id: 'r1-return', type: 'RETURN' }, { sales, invoices })).toBeNull();
    expect(billTargetFor({ id: 'SAL-Z', type: 'SALE' }, { sales: [{ id: 'SAL-Z', deleted_at: 'x' }], invoices })).toBeNull();
  });
});

describe('when a bill can be changed or deleted', () => {
  it('an ordinary bill: both allowed', () => {
    expect(billBlocks(credit, { invoices: [autoInv] })).toEqual({ edit: '', del: '' });
  });

  it('a bill with a return: both held with the return reason (W1b)', () => {
    const b = billBlocks(credit, { invoices: [autoInv], returnedSaleIds: new Set(['SAL-A1']) });
    expect(b.edit).toBe(REASONS.returned);
    expect(b.del).toBe(REASONS.returned);
  });

  it('a bill issued as a GST invoice: both held, the automatic INV- invoice never counts', () => {
    expect(gstInvoiceOf(credit, [autoInv])).toBeNull();
    expect(billBlocks(gstSale, { invoices: [gstInv] }).del).toContain('is a GST invoice');
  });

  it.each([{ irn: 'x', irn_status: 'SUCCESS' }, { irn_status: 'PENDING' }, { irn_status: 'PROCESSING' }])('%o: blocked, and no word of a portal cancel', (mark) => {
    const b = billBlocks(credit, { invoices: [{ ...autoInv, ...mark }] });
    for (const why of [b.edit, b.del]) {
      expect(why).toContain('no e-invoice was made on the GST portal');
      expect(why).not.toMatch(/within 24 hours|being generated|e-invoice number/);
    }
  });
  it('an IRN on the automatic invoice (pending or done) holds; a failed one does not', () => {
    expect(billBlocks(credit, { invoices: [{ ...autoInv, irn_status: 'PENDING' }] }).del).toContain('IRN');
    expect(billBlocks(credit, { invoices: [{ ...autoInv, irn_status: 'SUCCESS' }] }).edit).toContain('IRN');
    expect(billBlocks(credit, { invoices: [{ ...autoInv, irn_status: 'FAILED' }] }).del).toBe('');
    expect(hasIrn({ irn_status: 'NOT_APPLICABLE' })).toBe(false);
    expect(irnInvoiceOf(credit, [{ ...autoInv, irn: 'x', deleted_at: '2026' }])).toBeNull();
  });

  it('no Sales edit right: held with who to ask', () => {
    expect(billBlocks(credit, { canEdit: false }).del).toBe(REASONS.noRights);
  });

  it('saved copy (moneyGate): held with the hold reason, as the payment menu', () => {
    const hold = { held: true, reason: 'Waits for the latest figures.' };
    expect(billBlocks(credit, { hold })).toEqual({ edit: hold.reason, del: hold.reason });
  });

  it('offline desktop: delete held (needs the server), edit still allowed (it queues)', () => {
    const b = billBlocks(credit, { offline: true });
    expect(b.del).toBe(REASONS.offline);
    expect(b.edit).toBe('');
  });

  it('a voided bill cannot be edited', () => {
    expect(billBlocks({ ...credit, voided_at: 'x' }).edit).toBe(REASONS.voided);
  });
});

describe('what deleting a bill does (W3 figures)', () => {
  it('credit bill: balance drops by the whole bill, products and pieces counted, no cash book change', () => {
    const e = billDeleteEffect(credit, 16000);
    expect(e).toMatchObject({ total: 6000, credit: true, products: 2, pieces: 14, own: 0, drop: 6000, before: 16000, after: 10000 });
  });

  it('paid at the counter by UPI: balance unchanged, the 1,200 entry is the one removed (W3b)', () => {
    const e = billDeleteEffect(upi, 16000);
    expect(e).toMatchObject({ own: 1200, drop: 0, after: 16000 });
  });

  it('a counter bill partly paid by a later receipt: only its own money is taken out', () => {
    const s = { ...upi, paidAmount: 1200, receipt_paid: 700, totalAmount: 1200 };
    expect(ownMoney(s)).toBe(500);
    expect(billDeleteEffect(s, 3000)).toMatchObject({ own: 500, drop: 700, after: 2300 });
  });

  it('a deleted bill can leave an advance (negative after)', () => {
    expect(billDeleteEffect(credit, 2000).after).toBe(-4000);
  });

  it('no balance known: no after figure', () => {
    expect(billDeleteEffect(credit, null).after).toBeNull();
  });

  it('the server\'s stable refusal code is read from HINT', () => {
    expect(refusalCode({ message: 'x', hint: 'BILL_HAS_RETURN' })).toBe('BILL_HAS_RETURN');
    expect(refusalCode('plain')).toBeNull();
  });
});

describe('deleting a purchase bill', () => {
  const l1 = { id: 'PUR1', linked_product_id: 'P1', quantity: 10, total_amount: 1000, paid_amount: 300, payment_type: 'CREDIT' };
  const l2 = { id: 'PUR2', linked_product_id: 'P2', quantity: 4, total_amount: 1600, paid_amount: 0, payment_type: 'CREDIT' };
  const bill = { id: 'B1', lines: [l1, l2], supplier_name: 'Sup' };

  it('whole bill: stock out, what the supplier is owed less, the money paid with it back', () => {
    const f = purchaseDeleteFacts({ bill, owed: 5000 });
    expect(f).toMatchObject({ total: 2600, products: 2, pieces: 14, owedDrop: 700 + 1600, cashBack: 300, reason: '', wholeBill: true, after: 2700 });
  });

  it('one line of two: only that line', () => {
    const f = purchaseDeleteFacts({ bill, line: l2 });
    expect(f).toMatchObject({ total: 1600, pieces: 4, owedDrop: 1600, cashBack: 0, wholeBill: false });
  });

  it('a paid-now bill: owed unchanged, its cash comes back', () => {
    const cash = { id: 'PUR6', linked_product_id: 'P1', quantity: 2, total_amount: 200, paid_amount: 200, payment_type: 'CASH' };
    expect(purchaseDeleteFacts({ bill: { id: 'B6', lines: [cash] }, owed: 100 })).toMatchObject({ owedDrop: 0, cashBack: 200, after: 100 });
  });

  it('a part-paid cash line: the unpaid part leaves the supplier balance, only the paid part comes back', () => {
    const part = { id: 'PUR7', linked_product_id: 'P1', quantity: 2, total_amount: 200, paid_amount: 50, payment_type: 'CASH' };
    expect(purchaseDeleteFacts({ bill: { id: 'B7', lines: [part] }, owed: 150 })).toMatchObject({ owedDrop: 150, cashBack: 50, after: 0 });
  });

  it('no paid amount stored: credit paid nothing, cash paid in full', () => {
    const c = { id: 'PUR8', total_amount: 100, paid_amount: null, payment_type: 'CREDIT' };
    const k = { id: 'PUR9', total_amount: 100, payment_type: 'UPI' };
    expect(purchaseDeleteFacts({ bill: { id: 'B8', lines: [c, k] } })).toMatchObject({ owedDrop: 100, cashBack: 100 });
  });

  it('any payment against it holds it: says how many and how much, and what to do', () => {
    const f = purchaseDeleteFacts({ bill, payments: [{ id: 'SUPP-1', purchase_id: 'PUR2', amount: 200 }], fmt: (n) => `₹${n}` });
    expect(f.reason).toBe(PURCHASE_REASONS.payments(1, '₹200'));
    expect(f.reason).toContain('Delete it first');
  });

  it('a payment against another bill does not hold it', () => {
    expect(purchaseDeleteFacts({ bill, payments: [{ id: 'SUPP-2', purchase_id: 'PUR9', amount: 200 }] }).reason).toBe('');
  });

  it('a deleted payment does not hold it', () => {
    expect(purchaseDeleteFacts({ bill, payments: [{ id: 'SUPP-1', purchase_id: 'PUR2', amount: 200, deleted_at: 'x' }] }).reason).toBe('');
  });

  it('a purchase return: held', () => {
    expect(purchaseDeleteFacts({ bill, returns: [{ id: 'PR1', purchase_id: 'PUR1' }] }).reason).toBe(PURCHASE_REASONS.returned);
  });

  it('no right, saved copy, offline: held in that order of telling', () => {
    expect(purchaseDeleteFacts({ bill, canEdit: false }).reason).toBe(PURCHASE_REASONS.noRights);
    expect(purchaseDeleteFacts({ bill, hold: { held: true, reason: 'Wait' } }).reason).toBe('Wait');
    expect(purchaseDeleteFacts({ bill, offline: true }).reason).toBe(PURCHASE_REASONS.offline);
  });
});
