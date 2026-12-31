import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import PaymentPane from './PaymentPane';
import { checkoutMoney } from '../../lib/checkoutMoney';
import { owedAfterBill, resolvePaid, amountChips } from '../../lib/posPayment';
import { editBillAccount } from '../../lib/editBillAccount';
import { formatCurrency } from '../../../../lib/utils';

/**
 * Editing a saved bill: the client's balance already holds what this bill
 * left unpaid, so the block starts from the balance WITHOUT this bill and
 * the bill is counted once.
 */
const C = { id: 'c1', name: 'Ramesh Provisions' };
const pane = ({ owes, total, amount, method, editBill = null, client = C }) => {
  const paid = resolvePaid(amount, total, method === 'CREDIT').paid;
  const html = renderToStaticMarkup(
    <PaymentPane
      clientName={client.name} itemCount={3}
      money={checkoutMoney(total, amount, method, formatCurrency, owes)}
      owes={owes} owedAfter={owedAfterBill(owes, total, paid)} showOwes paidNow={paid} editBill={editBill}
      tiles={[{ type: 'CASH', key: 1 }, { type: 'CREDIT', key: 4 }]}
      method={method} onMethod={() => {}} subAccounts={null} paymentAccountId={null} onSubAccount={() => {}}
      amount={amount} onAmount={() => {}} amountRef={null}
      chips={amountChips(total, { credit: method === 'CREDIT', hasClient: true })} onBack={() => {}}
      fulfillmentType="PICKUP" onFulfillment={() => {}} deliveryDetails={{}} setDeliveryDetails={() => {}} client={client}
      serialLines={[]} lineImeis={{}} setImei={() => {}} unitOf={() => 'PCS'}
      accounts={[]} businessProfile={null} total={total}
      saveLabel="Save changes" onSave={() => {}} saveStatus="idle" saving={false}
      failure={null} failureRef="" onCheckHistory={() => {}}
    />,
  );
  return html.replace(/<[^>]+>/g, '|');
};
const has = (t, s) => expect(t).toContain(s);
const f = formatCurrency;

describe('editBillAccount (the figures)', () => {
  it('credit bill 3,000 unpaid, balance 10,000 incl. it; raise to 3,500 on credit', () => {
    const a = editBillAccount({ balance: 10000, clientId: 'c1', edit: { clientId: 'c1', total: 3000, paid: 0 }, total: 3500, paidNow: 0 });
    expect(a).toEqual({ owes: 7000, after: 10500, withoutThisBill: true, noteBase: 10000 });
  });
  it('part-paid bill 3,000 with 1,000 paid; lower to 2,500, same 1,000 paid', () => {
    const a = editBillAccount({ balance: 10000, clientId: 'c1', edit: { clientId: 'c1', total: 3000, paid: 1000 }, total: 2500, paidNow: 1000 });
    expect(a.owes).toBe(8000);
    expect(a.after).toBe(9500);
  });
  it('fully paid bill: nothing of it is in the balance; raise 3,000 -> 3,400 with 3,000 paid', () => {
    const a = editBillAccount({ balance: 5000, clientId: 'c1', edit: { clientId: 'c1', total: 3000, paid: 3000 }, total: 3400, paidNow: 3000 });
    expect(a.owes).toBe(5000);
    expect(a.after).toBe(5400);
  });
  it('the bill was another client\'s: the selected client\'s balance as is (no old client figure)', () => {
    const a = editBillAccount({ balance: 2000, clientId: 'c2', edit: { clientId: 'c1', total: 3000, paid: 0 }, total: 3000, paidNow: 0 });
    expect(a).toEqual({ owes: 2000, after: 5000, withoutThisBill: false, noteBase: 2000 });
  });
  it('the bill was a walk-in\'s: same', () => {
    const a = editBillAccount({ balance: 2000, clientId: 'c2', edit: { clientId: 'WALKIN', total: 3000, paid: 3000 }, total: 3000, paidNow: 0 });
    expect(a.owes).toBe(2000);
    expect(a.withoutThisBill).toBe(false);
  });
  it('new bill (no edit): balance + unpaid part, as before', () => {
    const a = editBillAccount({ balance: 2000, clientId: 'c1', edit: null, total: 3000, paidNow: 1000 });
    expect(a).toEqual({ owes: 2000, after: 4000, withoutThisBill: false, noteBase: 2000 });
  });
});

describe('the block on screen when editing', () => {
  it('credit bill raised: top line is without this bill, after counts it once, note vs the real balance', () => {
    const t = pane({ owes: 10000, total: 3500, amount: '', method: 'CREDIT', editBill: { clientId: 'c1', total: 3000, paid: 0 } });
    has(t, 'Owes you (without this bill)');
    has(t, f(7000));
    has(t, `+ ${f(3500)}`);
    has(t, f(10500));
    has(t, `${f(500)} more than now`);
  });
  it('part-paid bill lowered: less than now', () => {
    const t = pane({ owes: 10000, total: 2500, amount: '1000', method: 'CREDIT', editBill: { clientId: 'c1', total: 3000, paid: 1000 } });
    has(t, f(8000));
    has(t, f(9500));
    has(t, `${f(500)} less than now`);
  });
  it('fully paid bill kept fully paid: no change', () => {
    const t = pane({ owes: 5000, total: 3000, amount: '', method: 'CASH', editBill: { clientId: 'c1', total: 3000, paid: 3000 } });
    has(t, 'Owes you (without this bill)');
    has(t, f(5000));
    has(t, 'No change');
  });
  it('a new bill still reads "Owes you now" and the till\'s own after', () => {
    const t = pane({ owes: 10000, total: 3000, amount: '', method: 'CREDIT' });
    has(t, 'Owes you now');
    expect(t).not.toContain('without this bill');
    has(t, f(13000));
  });
  it('client changed on the edited bill: plain "Owes you now" on the new client\'s balance', () => {
    const t = pane({ owes: 2000, total: 3000, amount: '', method: 'CREDIT', editBill: { clientId: 'c1', total: 3000, paid: 0 }, client: { id: 'c2', name: 'Other Client' } });
    has(t, 'Owes you now');
    has(t, f(5000));
  });
});
