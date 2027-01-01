import React from 'react';
import { Banknote, ChevronDown, ChevronLeft, CreditCard, FileText, Landmark, Smartphone, Store, Truck } from 'lucide-react';
import SaveButton from '../../../../components/motion/SaveButton';
import { formatCurrency, cn } from '../../../../lib/utils';
import Kbd from './Kbd';
import SaveFailedCard from './SaveFailedCard';
import DeliveryFields from './DeliveryFields';
import SerialFields from './SerialFields';
import UpiQr from './UpiQr';
import ClientAccount from './ClientAccount';
import { editBillAccount } from '../../lib/editBillAccount';
import { upiAmount } from '../../lib/posPayment';

const secHead = 'font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute';
const ICON = { CASH: Banknote, UPI: Smartphone, BANK: Landmark, CARD: CreditCard, CREDIT: FileText };
// Tile words and the credit hint are the phone's (add_sale_screen.dart):
// the phone's checkout is the approved wording.
const LABEL = { CASH: 'Cash', UPI: 'UPI', BANK: 'Bank', CARD: 'Card', CREDIT: 'Credit' };

const TONE = {
  due: 'bg-ink text-white', credit: 'bg-ink text-white', change: 'bg-good text-white',
  exact: 'bg-good text-white', short: 'bg-amber text-white', 'change-or-credit': 'bg-ink text-white',
};

/**
 * Left pane, payment step. The bill stays on the right. The big panel says
 * plainly where the money goes (lib checkoutMoney). Under it, for any named
 * client, the "Client account" block (owes now, + this bill, - paying now,
 * = after); its "after" is the till's own owedAfterBill, passed in. Methods are
 * tiles with Alt+1..4, amounts are chips, delivery is the same fields as
 * before. A failed save shows the error card in place of the money panel.
 */
/**
 * New bill: the till's own figures. Editing a saved bill: the balance without
 * this bill, so the bill is not counted twice (lib/editBillAccount).
 */
function accountFigures({ owes, owedAfter, editBill, client, total, paidNow }) {
  if (!editBill) return { owes, after: owedAfter };
  const a = editBillAccount({ balance: owes, clientId: client?.id, edit: editBill, total, paidNow });
  return { owes: a.owes, after: a.after, noteBase: a.noteBase, withoutThisBill: a.withoutThisBill };
}

export default function PaymentPane({
  clientName, itemCount, money, owes, owedAfter, showOwes, paidNow = 0, editBill = null,
  tiles, method, methodNote = '', onMethod, subAccounts, paymentAccountId, onSubAccount,
  amount, onAmount, amountRef, chips, onBack,
  fulfillmentType, onFulfillment, deliveryDetails, setDeliveryDetails, client,
  serialLines, lineImeis, setImei, unitOf,
  accounts, businessProfile, total,
  saveLabel, onSave, saveStatus, saving, failure, failureRef, onCheckHistory,
}) {
  const isCredit = method === 'CREDIT';
  return (
    <section className="flex flex-col gap-4 min-h-0 h-full overflow-y-auto" aria-label="Payment">
      <div className="flex items-center gap-3.5 shrink-0">
        <button type="button" onClick={onBack} aria-keyshortcuts="Escape"
          className="inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-body hover:text-ink">
          <ChevronLeft size={15} /> Back to bill <Kbd>Esc</Kbd>
        </button>
        <h2 className="font-tight text-[20px] font-semibold tracking-[-0.02em] text-ink">Payment</h2>
        <span className="text-[13px] text-body truncate">{[clientName, `${itemCount} item${itemCount === 1 ? '' : 's'}`].filter(Boolean).join(' · ')}</span>
      </div>

      <div className="grid grid-cols-1 xl:grid-cols-2 gap-[22px]">
        <div className="min-w-0">
          {failure ? (
            <SaveFailedCard failure={failure} reference={failureRef} onCheckHistory={onCheckHistory}
              onRetry={onSave} onBack={onBack} retrying={saving} />
          ) : (
            <div className={cn('rounded-2xl px-6 py-[22px] flex flex-col gap-1.5', TONE[money.tone] || 'bg-ink text-white')} aria-live="polite" data-testid="pos-money">
              <span className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-white/70">{money.label}</span>
              <b className="font-tight text-[44px] leading-[1.05] font-semibold tracking-[-0.03em] tabular-nums">{formatCurrency(money.value)}</b>
              {money.sub && <span className="text-[13px] text-white/80">{money.sub}</span>}
            </div>
          )}
          {showOwes && (
            <ClientAccount name={clientName} {...accountFigures({ owes, owedAfter, editBill, client, total, paidNow })}
              bill={total} paying={paidNow} />
          )}
        </div>

        <div className="min-w-0">
          <div className={cn(secHead, 'mb-2')}>How is it paid</div>
          <div className="grid grid-cols-4 gap-2" role="radiogroup" aria-label="Payment method">
            {tiles.map((t) => {
              const Icon = ICON[t.type] || Landmark;
              const on = method === t.type;
              return (
                <button key={t.type} type="button" data-card role="radio" aria-checked={on} disabled={t.disabled}
                  aria-keyshortcuts={t.key ? `Alt+${t.key}` : undefined}
                  onClick={() => onMethod(t)}
                  className={cn('m-press relative flex flex-col items-center gap-[5px] rounded-xl border px-2 pt-3.5 pb-2.5 text-center',
                    on ? 'border-amber bg-[#FFFAF2] shadow-[inset_0_0_0_1px_var(--color-amber)]' : 'border-line hover:bg-tile',
                    t.disabled && 'opacity-50 cursor-not-allowed')}>
                  {t.key && <Kbd className="absolute left-1.5 top-1.5 ml-0 !text-[10px]">Alt {t.key}</Kbd>}
                  <Icon size={18} className="text-ink-2" />
                  <b className="font-tight text-[13px] font-semibold text-ink">{LABEL[t.type]}</b>
                  {t.hint && <small className="text-[11px] leading-tight text-amber-text">{t.hint}</small>}
                </button>
              );
            })}
          </div>

          {methodNote && <p role="status" className="mt-2.5 text-[12.5px] leading-snug text-amber-text">{methodNote}</p>}

          {subAccounts && subAccounts.accs.length > 1 && (
            <div className="mt-2.5 flex items-center gap-2 text-[12.5px] text-body">
              <span id="co-account-label">Account</span>
              <div className="relative">
                <select aria-labelledby="co-account-label" value={paymentAccountId || subAccounts.defaultAcc.id}
                  onChange={(e) => onSubAccount(e.target.value)}
                  className="appearance-none rounded-pill bg-surface pl-3 pr-8 py-[5px] font-tight text-[12.5px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] outline-none cursor-pointer">
                  {subAccounts.accs.map((a) => <option key={a.id} value={a.id}>{a.name}{a.is_default ? ' (Default)' : ''}</option>)}
                </select>
                <ChevronDown size={13} className="absolute right-2.5 top-1/2 -translate-y-1/2 text-mute pointer-events-none" />
              </div>
            </div>
          )}

          {method === 'UPI' && <UpiQr accounts={accounts} paymentAccountId={paymentAccountId} businessProfile={businessProfile} total={upiAmount(amount, total)} />}

          <label htmlFor="co-amount" className={cn(secHead, 'block mt-[18px] mb-2')}>
            {isCredit ? 'Part payment now' : 'Amount received'}
          </label>
          <div className="relative">
            <span className="absolute left-4 top-1/2 -translate-y-1/2 text-[20px] text-mute pointer-events-none">₹</span>
            <input id="co-amount" ref={amountRef} type="number" step="0.01" min="0" inputMode="decimal"
              data-pos-amount
              placeholder={isCredit ? 'Optional. Rest goes on credit' : 'Paid in full'}
              value={amount} onChange={(e) => onAmount(e.target.value)}
              className="w-full h-[54px] rounded-[14px] bg-surface pl-10 pr-4 font-tight text-[20px] font-semibold text-ink tabular-nums outline-none shadow-[inset_0_0_0_1px_var(--color-line)] focus:shadow-[inset_0_0_0_2px_var(--color-ink)] placeholder:font-normal placeholder:text-mute" />
          </div>
          <div className="flex flex-wrap gap-1.5 mt-2">
            {chips.map((c) => (
              <button key={c.key} type="button" onClick={() => onAmount(c.value === 0 ? '0' : String(c.value))}
                className="m-press rounded-pill bg-well px-3 py-1.5 font-tight text-[12.5px] font-semibold text-ink-2 hover:bg-[#E8E8E7] tabular-nums">
                {c.label ? (c.key === 'exact' ? `Exact ${formatCurrency(c.value)}` : c.label) : formatCurrency(c.value)}
              </button>
            ))}
          </div>

          <div className={cn(secHead, 'mt-[18px] mb-2')}>Fulfilment</div>
          <div className="inline-flex w-full rounded-pill bg-well p-[3px]" role="radiogroup" aria-label="Fulfilment">
            {[['PICKUP', 'Store pickup', Store], ['DELIVERY', 'Delivery', Truck]].map(([k, label, Icon]) => (
              <button key={k} type="button" role="radio" aria-checked={fulfillmentType === k} onClick={() => onFulfillment(k)}
                className={cn('m-press flex-1 inline-flex items-center justify-center gap-1.5 px-3 py-[7px] rounded-pill font-tight text-[13px] font-semibold',
                  fulfillmentType === k ? 'bg-ink text-white' : 'text-body hover:text-ink')}>
                <Icon size={14} /> {label}
              </button>
            ))}
          </div>
          {fulfillmentType === 'DELIVERY' && (
            <DeliveryFields deliveryDetails={deliveryDetails} setDeliveryDetails={setDeliveryDetails} client={client} />
          )}

          <SerialFields serialLines={serialLines} lineImeis={lineImeis} setImei={setImei} unitOf={unitOf} />

          {!failure && (
            /* Stays in view on a short screen (1024x768) while the pane scrolls. */
            <div className="sticky bottom-0 bg-surface pt-1 pb-0.5 -mb-0.5">
            <SaveButton
              variant="amber"
              onClick={onSave}
              disabled={saving}
              status={saveStatus}
              savingLabel="Saving"
              aria-keyshortcuts="Enter"
              data-testid="pos-save"
              className="w-full mt-4 !h-[52px] !rounded-[14px] !text-[15px] font-tight !font-semibold"
              idleLabel={<span className="inline-flex items-center">{saveLabel}<Kbd onDark>Enter</Kbd></span>}
            />
            </div>
          )}
        </div>
      </div>
    </section>
  );
}
