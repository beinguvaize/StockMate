import React, { useState } from 'react';
import { todayISOInAppTZ } from '../../../../lib/utils';
import { Button } from '../../../../components/ui/button';
import { Input } from '../../../../components/ui/input';
import OptionCard from '../../../../components/ui/OptionCard';
import Dialog from '../../../../components/ui/Dialog';
import SaveButton, { useSaveStatus } from '../../../../components/motion/SaveButton';
import FieldError from '../../../../components/motion/FieldError';
import PaymentFailure from '../../../../components/clients/PaymentFailure';
import { checkedText, repeatText } from '../../../../lib/clientPaymentCheck';
import { classifyWrite } from '../../../../lib/serverReach';
import { useLater } from '../../../../hooks/useLater';

// ─── Outstanding Collection Prompt ───────────────────────────────────────────
// Opened from the saved step's "collect older dues" row when the client has an unpaid balance.
// Two modes:
//   excess > 0  → customer already overpaid the bill; offer to apply excess
//                 to their outstanding or give it back as change.
//   excess = 0  → normal payment; ask if cashier wants to collect outstanding now.
export default function OutstandingPromptModal({ clientId, clientName, outstanding, excess, paymentMethod, currency, onRecordPayment, unsurePayment, onCheck, onClose }) {
  const [collectAmt, setCollectAmt]   = useState(outstanding.toFixed(2));
  const [method, setMethod]           = useState(paymentMethod === 'CREDIT' ? 'CASH' : paymentMethod);
  const [busy, setBusy]               = useState(false);
  const [collectErr, setCollectErr]   = useState('');
  // A payment that may have saved: no second one, and no change handed back,
  // until the server has been asked whether it did.
  const [unsure, setUnsure]           = useState(() => unsurePayment?.(clientId) || null);
  const [checked, setChecked]         = useState(null); // the server's answer
  const [repeat, setRepeat]           = useState('');   // the server only repeated an earlier payment
  const settled = !!checked && checked.state !== 'missing';
  const collectState = useSaveStatus();
  const [later] = useLater();
  const fmt   = (v) => `${currency}${Number(v).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;

  const collect = async (amount) => {
    if (unsure || settled) return;
    setChecked(null);
    setRepeat('');
    if (!amount || amount <= 0) { onClose(); return; }
    setBusy(true);
    setCollectErr('');
    collectState.start();
    let r;
    try { r = await onRecordPayment(clientId, amount, todayISOInAppTZ(), 'Collected at POS', [], method); }
    catch (e) { r = { success: false, error: e }; }
    setBusy(false);
    if (r && r.success === false) {
      // Real reason, dialog stays open so the cashier can retry; unless it may
      // have saved, which is never "not recorded".
      const error = r.cause || r.error;
      if (error && classifyWrite(error).maySaved) setUnsure(error);
      else setCollectErr(`Payment not recorded: ${r.error?.message || r.error || 'unknown error'}`);
      collectState.fail();
      return;
    }
    if (r?.repeatOf) { setRepeat(repeatText(r.repeatOf, currency)); collectState.fail(); return; }
    collectState.ok();
    later(onClose, 700);
  };

  const mayHaveSaved = (
    <>
      <PaymentFailure error={unsure} className="mt-3" onCheck={onCheck && (() => onCheck(clientId))}
        onChecked={(result) => { setUnsure(null); setChecked(result); }} />
      {checked && <p role="status" className="mt-3 rounded-[10px] bg-tile px-3 py-2 text-[12.5px] text-ink">{checkedText(checked, currency)}</p>}
      {repeat && <p role="status" className="mt-3 rounded-[10px] bg-tile px-3 py-2 text-[12.5px] text-ink">{repeat}</p>}
    </>
  );

  const methods = ['CASH', 'UPI', 'BANK'];
  const methodLabel = { CASH: 'Cash', UPI: 'UPI', BANK: 'Bank' };
  const initials = String(clientName || '?').trim().split(/\s+/).slice(0, 2).map(w => w[0]).join('').toUpperCase() || '?';

  // Escape, the scrim and the close button all mean "not now" (the same as
  // Skip / Give as change), but never while a payment is being recorded: the
  // answer, and any error, has to land somewhere the cashier can see it.
  return (
    <Dialog
      open
      onClose={() => { if (!busy) onClose(); }}
      title={
        <span className="flex items-center gap-3">
          <span className="grid place-items-center w-10 h-10 shrink-0 rounded-full bg-amber-soft font-tight text-[13px] font-semibold text-amber-text">{initials}</span>
          <span className="min-w-0">
            <span className="block truncate">{clientName}</span>
            <span className="block mt-0.5 font-ui text-[13px] font-normal tracking-normal text-amber-text tabular-nums">{fmt(outstanding)} outstanding</span>
          </span>
        </span>
      }
    >
          {excess > 0 ? (
            /* ── Excess mode ── */
            <>
              <p className="text-[14.5px] text-ink-2">
                Customer paid <b className="font-tight font-semibold text-ink tabular-nums">{fmt(excess)}</b> extra.
                Apply it to their balance?
              </p>

              <div className="mt-2 space-y-2">
                {/* Apply to outstanding */}
                <OptionCard
                  variant="choice"
                  primary
                  disabled={busy || !!unsure || settled}
                  onClick={() => collect(excess)}
                  title={`Apply ${fmt(excess)} to outstanding`}
                  hint={`Balance ${fmt(outstanding)} → ${fmt(outstanding - excess)} · change ${currency}0`}
                />

                {/* Give change */}
                <OptionCard
                  variant="choice"
                  disabled={busy || !!unsure || settled}
                  onClick={onClose}
                  title={`Give ${fmt(excess)} as change`}
                  hint={`Outstanding stays ${fmt(outstanding)}`}
                />
              </div>
              <FieldError message={collectErr} />
              {mayHaveSaved}

              {/* Cancel for excess mode */}
              <div className="flex mt-4">
                <Button variant="secondary" onClick={onClose} disabled={busy}>{settled ? 'Done' : 'Cancel'}</Button>
              </div>
            </>
          ) : (
            /* ── Collect mode ── */
            <>
              <p className="text-[14.5px] text-ink-2">Collect outstanding payment now?</p>

              {/* Amount */}
              <div className="mt-3.5">
                <label htmlFor="collect-amt" className="block mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2">Amount</label>
                <div className="relative">
                  <span className="absolute left-3 top-1/2 -translate-y-1/2 text-[13.5px] text-mute pointer-events-none">{currency}</span>
                  <Input
                    id="collect-amt"
                    type="number"
                    value={collectAmt}
                    onChange={e => setCollectAmt(e.target.value)}
                    className="pl-7"
                    min="0"
                    max={outstanding}
                  />
                </div>
              </div>

              {/* Method */}
              <div className="mt-3.5">
                <span className="block mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2">Method</span>
                <div className="inline-flex w-full rounded-pill bg-well p-[3px]" role="group" aria-label="Method">
                  {methods.map(m => (
                    <button
                      key={m}
                      type="button"
                      onClick={() => setMethod(m)}
                      aria-pressed={method === m}
                      className={`m-press flex-1 px-3 py-[7px] rounded-pill font-tight text-[13px] font-semibold ${
                        method === m
                          ? 'bg-ink text-white'
                          : 'text-body hover:text-ink'
                      }`}
                    >
                      {methodLabel[m]}
                    </button>
                  ))}
                </div>
              </div>

              {/* Actions */}
              <div className="flex gap-2 mt-5">
                <Button variant="secondary" className="flex-1" onClick={onClose} disabled={busy}>
                  {settled ? 'Done' : 'Skip'}
                </Button>
                <SaveButton
                  variant="amber"
                  onClick={() => collect(Math.min(parseFloat(collectAmt) || 0, outstanding))}
                  disabled={busy || !!unsure || settled || !parseFloat(collectAmt)}
                  status={collectState.status}
                  savingLabel="Recording"
                  idleLabel={`Collect ${fmt(Math.min(parseFloat(collectAmt)||0, outstanding))}`}
                  className="flex-[2] font-tight !font-semibold"
                />
              </div>
              <FieldError message={collectErr} />
              {mayHaveSaved}
            </>
          )}
    </Dialog>
  );
}
