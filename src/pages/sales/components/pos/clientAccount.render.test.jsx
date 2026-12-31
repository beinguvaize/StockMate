import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import PaymentPane from './PaymentPane';
import { checkoutMoney } from '../../lib/checkoutMoney';
import { owedAfterBill, resolvePaid, amountChips } from '../../lib/posPayment';
import { formatCurrency } from '../../../../lib/utils';
import { clientAccountView } from '../../../../lib/balanceState';

/**
 * The payment step's "Client account" block (approved mockup client-balance
 * 5, variants A-D), rendered with the till's own figures: paying now is
 * resolvePaid's paid (capped at the bill) and "after" is owedAfterBill, the
 * values InvoiceBuilder already works out and passes in.
 */
const pane = ({ owes, total, amount, method, named = true }) => {
  const paid = resolvePaid(amount, total, method === 'CREDIT').paid;
  const html = renderToStaticMarkup(
    <PaymentPane
      clientName={named ? 'Ramesh Provisions' : 'Walk-in'} itemCount={3}
      money={checkoutMoney(total, amount, method, formatCurrency, owes)}
      owes={owes} owedAfter={owedAfterBill(owes, total, paid)} showOwes={named} paidNow={paid}
      tiles={[{ type: 'CASH', key: 1 }, { type: 'CREDIT', key: 4 }]}
      method={method} onMethod={() => {}} subAccounts={null} paymentAccountId={null} onSubAccount={() => {}}
      amount={amount} onAmount={() => {}} amountRef={null}
      chips={amountChips(total, { credit: method === 'CREDIT', hasClient: named })} onBack={() => {}}
      fulfillmentType="PICKUP" onFulfillment={() => {}} deliveryDetails={{}} setDeliveryDetails={() => {}} client={null}
      serialLines={[]} lineImeis={{}} setImei={() => {}} unitOf={() => 'PCS'}
      accounts={[]} businessProfile={null} total={total}
      saveLabel="Save bill" onSave={() => {}} saveStatus="idle" saving={false}
      failure={null} failureRef="" onCheckHistory={() => {}}
    />,
  );
  return { html, paid, after: owedAfterBill(owes, total, paid) };
};
const f = formatCurrency;
const text = (html) => html.replace(/<[^>]+>/g, '|');

describe('Client account on the payment step', () => {
  it('the drawing: owes 18,450, bill 3,240, 1,000 now on credit -> will owe 20,690, 2,240 more', () => {
    const { html } = pane({ owes: 18450, total: 3240, amount: '1000', method: 'CREDIT' });
    const t = text(html);
    expect(t).toContain('Client account · Ramesh Provisions');
    expect(t).toContain(`|Owes you now|`);
    expect(t).toContain(`|${f(18450)}|`);
    expect(t).toContain(`+ ${f(3240)}`);
    expect(t).toContain(`− ${f(1000)}`);
    expect(t).toContain('|Will owe you after|');
    expect(t).toContain(`|${f(20690)}|`);
    expect(t).toContain(`${f(2240)} more than now`);
    expect(html).toContain('data-after="owes"');
    // The old tiles are gone.
    expect(t).not.toContain('Already owes');
  });

  it('A · paid in full in cash: after = what they owed before, "No change"', () => {
    const { html, after } = pane({ owes: 18450, total: 3240, amount: '', method: 'CASH' });
    expect(after).toBe(18450);
    const t = text(html);
    expect(t).toContain(`− ${f(3240)}`);
    expect(t).toContain('|Will owe you after|');
    expect(t).toContain('|No change|');
  });

  it('B · credit, nothing paid: all of the bill goes on account', () => {
    const { html } = pane({ owes: 18450, total: 3240, amount: '0', method: 'CREDIT' });
    const t = text(html);
    expect(t).toContain(`− ${f(0)}`);
    expect(t).toContain(`|${f(21690)}|`);
    expect(t).toContain(`${f(3240)} more than now`);
  });

  it('C · advance covers the bill: green "Advance left after", the part used', () => {
    const { html } = pane({ owes: -2000, total: 1500, amount: '0', method: 'CREDIT' });
    const t = text(html);
    expect(t).toContain('|Advance now|');
    expect(t).toContain(`|${f(2000)}|`);
    expect(t).toContain('|Advance left after|');
    expect(t).toContain(`|${f(500)}|`);
    expect(t).toContain(`${f(1500)} used`);
    expect(html).toContain('data-after="advance"');
    expect(html).toContain('bg-good-soft');
  });

  it('D · advance runs out: red "Will owe you after", "Advance used up"', () => {
    const { html } = pane({ owes: -2000, total: 3240, amount: '0', method: 'CREDIT' });
    const t = text(html);
    expect(t).toContain('|Will owe you after|');
    expect(t).toContain(`|${f(1240)}|`);
    expect(t).toContain('|Advance used up|');
    expect(html).toContain('bg-bad-soft');
  });

  it('advance paid in full: the advance is untouched, a grey footer', () => {
    const v = clientAccountView({ owes: -2000, bill: 3240, paying: 3240, after: -2000 });
    expect(v.after).toMatchObject({ state: 'advance', label: 'Advance left after', abs: 2000, tone: 'settled' });
    expect(v.after.note.kind).toBe('same');
  });

  it('a settled client is shown too', () => {
    const { html } = pane({ owes: 0, total: 500, amount: '', method: 'CASH' });
    const t = text(html);
    expect(t).toContain('|Settled now|');
    expect(t).toContain('|Settled after|');
  });

  it('paying now counts at most the bill (cash over the bill stays in the money panel)', () => {
    const { html, paid } = pane({ owes: 18450, total: 3240, amount: '5000', method: 'CASH' });
    expect(paid).toBe(3240);
    expect(text(html)).toContain(`− ${f(3240)}`);
    expect(text(html)).not.toContain(`− ${f(5000)}`);
  });

  it('walk-in: no block, the pane is as before', () => {
    const { html } = pane({ owes: 0, total: 3240, amount: '', method: 'CASH', named: false });
    expect(html).not.toContain('pos-client-account');
    expect(html).not.toContain('Client account');
  });
});

describe('the bill pane client chip on the payment step', () => {
  it('carries the balance, red for owes, green for advance; none for walk-in', async () => {
    const { vi } = await import('vitest');
    vi.doMock('../../../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
    const { default: ClientPicker } = await import('./ClientPicker');
    const chip = (clients, id) => renderToStaticMarkup(
      <ClientPicker clients={clients} selectedId={id} onSelect={() => {}} open={false} onOpenChange={() => {}} locked />);
    const owes = chip([{ id: 'c', name: 'Ramesh Provisions', phone: '98470 11234', outstanding_balance: 18450 }], 'c');
    expect(owes).toContain('data-balance="owes"');
    expect(owes).toContain(f(18450));
    expect(owes).toContain('Owes you');
    const adv = chip([{ id: 'c', name: 'R', outstanding_balance: -2000 }], 'c');
    expect(adv).toContain('data-balance="advance"');
    expect(chip([], 'WALKIN')).not.toContain('data-balance');
  });
});
