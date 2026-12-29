/**
 * Pieces of the purchase GST boards (wpgst-01..05), shared by the New
 * Purchase page and the bill edit page. Figures come from purchaseGstBill;
 * nothing here works out money on its own.
 */
import React, { useState } from 'react';
import { Check, AlertTriangle, Info, ChevronDown } from 'lucide-react';
import { Button } from '../../../components/ui/button';
import { supplierGstinInfo, gstinDraftInfo, basisHint } from '../../../lib/purchaseGstBill';
import { resolveRegistrationType, REG_TYPES } from '../../../lib/gstDocument';

const inr = (n) => `₹${Number(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
const num = (n) => Number(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });

export const NewBadge = () => (
  <span className="ml-1.5 inline-block rounded-pill bg-info-soft px-[7px] py-px align-[1px] font-tight text-[10.5px] font-semibold text-info-text">New</span>
);

/**
 * Under the supplier: GSTIN and which tax applies, or the no-GSTIN warning
 * with "Add GSTIN" (board 02). Saving writes suppliers.gstin through
 * `onSave(supplierId, gstin)`, which returns { error } and is shown as is.
 */
export function SupplierGstinLine({ supplier, business, onSave }) {
  const info = supplierGstinInfo(supplier?.gstin, business);
  const [open, setOpen] = useState(false);
  const [draft, setDraft] = useState('');
  const [saving, setSaving] = useState(false);
  const [err, setErr] = useState('');
  const d = gstinDraftInfo(draft, business);

  if (info.valid) {
    return (
      <div data-testid="supplier-gstin" className="mt-1.5 flex items-center gap-2 text-[12px] text-good-text">
        <Check size={14} strokeWidth={2.4} className="shrink-0" />
        <span><b className="font-tight text-[12.5px] font-semibold tracking-[0.02em] text-ink">GSTIN {info.gstin}</b> · {info.note}</span>
      </div>
    );
  }
  const save = async () => {
    if (!d.ok || !onSave) return;
    setSaving(true); setErr('');
    let res;
    try { res = await onSave(supplier.id, d.gstin); } catch (e) { res = { error: e }; }
    setSaving(false);
    if (res?.error) {
      // Never swallowed: the reason goes on screen and the box stays open.
      console.error('[purchase] supplier GSTIN not saved', res.error);
      setErr(res.error.message || String(res.error));
      return;
    }
    setOpen(false); setDraft('');
  };
  return (
    <div className="relative">
      <div data-testid="supplier-no-gstin" className="mt-1.5 flex items-start gap-2 text-[12px] leading-[1.4] text-amber-text">
        <AlertTriangle size={14} strokeWidth={2.4} className="mt-px shrink-0" />
        <span>
          {info.note}{' '}
          {onSave && (
            <button type="button" onClick={() => setOpen((o) => !o)}
              className="font-tight text-[12px] font-semibold underline underline-offset-2">Add GSTIN</button>
          )}
        </span>
      </div>
      {open && (
        <div role="dialog" aria-label={`Add GSTIN for ${supplier.name}`}
          className="menu-pop absolute z-20 mt-2 w-[330px] break-words rounded-[14px] bg-surface p-3.5 shadow-[0_0_0_1px_rgba(17,20,24,0.06),0_18px_44px_-14px_rgba(17,20,24,0.4)]">
          <h4 className="font-tight text-[14px] font-semibold">Add GSTIN for {supplier.name}</h4>
          <p className="mt-0.5 text-[12px] leading-[1.4] text-body">Printed at the top of their bill. Saved on the supplier for every bill.</p>
          <input autoFocus aria-label="Supplier GSTIN" value={draft} maxLength={15}
            onChange={(e) => { setDraft(e.target.value.toUpperCase()); setErr(''); }}
            onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); save(); } if (e.key === 'Escape') setOpen(false); }}
            className="mt-2.5 h-10 w-full rounded-[10px] px-3 font-tight text-[14px] font-semibold tracking-[0.06em] shadow-[inset_0_0_0_2px_var(--color-ink)] outline-none" />
          {d.note && (
            <div className={`mt-1.5 flex items-center gap-1.5 text-[12px] ${d.ok ? 'text-good-text' : 'text-mute'}`}>
              {d.ok && <Check size={13} strokeWidth={2.4} />}{d.note}
            </div>
          )}
          <p className="mt-1.5 text-[12px] leading-[1.4] text-mute">Bills already saved from them stay not claimable until opened and saved again.</p>
          {err && <p role="alert" className="mt-1.5 text-[12px] font-semibold text-bad-text">GSTIN not saved: {err}</p>}
          <div className="mt-3 flex justify-end gap-2">
            <Button type="button" variant="secondary" className="!flex-none" onClick={() => setOpen(false)}>Cancel</Button>
            <Button type="button" className="!flex-none" disabled={!d.ok || saving} onClick={save}>{saving ? 'Saving…' : 'Save to supplier'}</Button>
          </div>
        </div>
      )}
    </div>
  );
}

/** "Prices on the bill are  Before GST | With GST" (per bill). */
export function PricesBasisToggle({ value, onChange, savedNoGst = false }) {
  const opt = (on, label, v) => (
    <button type="button" role="radio" aria-checked={on} onClick={() => onChange(v)}
      className={`whitespace-nowrap rounded-pill px-[15px] py-[7px] font-tight text-[13px] font-semibold ${on ? 'bg-ink text-white' : 'text-body hover:text-ink'}`}>
      {label}
    </button>
  );
  return (
    <div>
      <span className="mb-1.5 block font-tight text-[12.5px] font-semibold text-ink-2">Prices on the bill are<NewBadge /></span>
      <div role="radiogroup" aria-label="Prices on the bill are" className="inline-flex h-10 items-center rounded-pill bg-well p-[3px]">
        {opt(!value, 'Before GST', false)}
        {opt(!!value, 'With GST', true)}
      </div>
      <span data-testid="basis-hint" className="mt-1 block text-[12px] text-mute">{basisHint(!!value, { savedNoGst })}</span>
    </div>
  );
}

const RATES = ['0', '0.25', '3', '5', '12', '18', '28', '40'];

/** GST % for one line. Blank = no rate: "Add", amber, as drawn on board 05. */
export function GstRateSelect({ value, onChange, fromProduct = false }) {
  const v = value === null || value === undefined ? '' : String(value);
  const blank = v === '';
  const opts = RATES.includes(v) || blank ? RATES : [...RATES, v];
  return (
    <div>
      <div className="relative">
        <select aria-label="GST rate, percent" value={v} onChange={(e) => onChange(e.target.value)}
          title="GST rate on this line, as printed on the supplier's bill. Leave blank if the bill shows none."
          className={`h-[34px] w-full appearance-none rounded-[9px] pl-2.5 pr-6 font-tight text-[13px] font-semibold outline-none focus:shadow-[inset_0_0_0_2px_var(--color-ink)] ${blank ? 'bg-[#FFF8EC] text-amber-text shadow-[inset_0_0_0_1.5px_#F0B54F]' : 'bg-well text-ink'}`}>
          <option value="">{blank ? 'Add' : 'None'}</option>
          {opts.map((r) => <option key={r} value={r}>{r}%</option>)}
        </select>
        <ChevronDown size={12} strokeWidth={2.2} className={`pointer-events-none absolute right-2 top-1/2 -translate-y-1/2 ${blank ? 'text-amber-text' : 'text-mute'}`} />
      </div>
      {fromProduct && <span className="mt-1 block pl-0.5 text-[11.5px] leading-[1.35] text-mute">from product</span>}
    </div>
  );
}

/**
 * "Check against the paper bill", then the credit pill (boards 01-03, 05).
 * roundOff null hides the round off row (server without 20270163).
 */
export function GstCheckBlock({ bill, supplierHasGstin, roundOff, onRoundOff, roundOffMsg, creditLabel = 'Credit you can claim' }) {
  const none = bill.recordedLines === 0;
  const row = 'flex justify-between py-[3px] text-[13px] text-body';
  const val = 'font-tight text-[13px] font-medium tabular-nums text-ink-2';
  const nr = <span className="font-tight text-[13px] font-medium text-amber-text">not recorded</span>;
  return (
    <>
      <div data-testid="bill-gst" className="mt-3.5 rounded-xl border border-line px-3.5 py-3">
        <h4 className="mb-2 font-tight text-[12px] font-semibold text-ink-2">Check against the paper bill</h4>
        <div className={row}><span>Taxable value</span>{none ? nr : <span className={val}>{num(bill.taxable)}</span>}</div>
        {none ? (
          <div className={row}><span>GST</span>{nr}</div>
        ) : bill.interstate ? (
          <div className={row}><span>IGST</span><span className={val}>{num(bill.igst)}</span></div>
        ) : (
          <>
            <div className={row}><span>CGST</span><span className={val}>{num(bill.cgst)}</span></div>
            <div className={row}><span>SGST</span><span className={val}>{num(bill.sgst)}</span></div>
          </>
        )}
        {roundOff !== null && roundOff !== undefined && (
          <div className={`${row} items-center`}>
            <label htmlFor="pgst-roundoff">Round off</label>
            <input id="pgst-roundoff" type="number" step="0.01" min="-1" max="1" placeholder="0.00"
              aria-invalid={!!roundOffMsg} value={roundOff} onChange={(e) => onRoundOff(e.target.value)}
              className={`h-7 w-[76px] rounded-md bg-well px-2 text-right font-tight text-[13px] tabular-nums outline-none focus:shadow-[inset_0_0_0_1.5px_var(--color-ink)] ${roundOffMsg ? 'shadow-[inset_0_0_0_1.5px_var(--color-bad)]' : ''}`} />
          </div>
        )}
        {roundOffMsg && <p role="alert" className="text-[11.5px] font-semibold text-bad-text">{roundOffMsg}</p>}
        <div className="mt-1.5 flex justify-between border-t border-line pt-[9px] font-tight text-[14px] font-semibold text-ink">
          <span>Bill total</span><span className="tabular-nums">{inr(bill.billTotal)}</span>
        </div>
        <p className="mt-1.5 text-[11.5px] leading-[1.4] text-mute">
          {none ? 'Add a rate on each line to work out the GST.'
            : bill.notRecorded > 0 ? `${bill.notRecorded} line${bill.notRecorded === 1 ? ' has' : 's have'} no GST rate, so no tax is saved for ${bill.notRecorded === 1 ? 'it' : 'them'}.`
              : 'Should match the total printed on the bill.'}
        </p>
      </div>
      <div data-testid="bill-itc"
        className={`mt-2 flex items-center justify-between rounded-[10px] px-3 py-[9px] text-[13px] ${bill.claimable > 0 ? 'bg-good-soft text-good-text' : 'bg-well text-body'}`}>
        <span>
          {creditLabel}
          {!supplierHasGstin && !none && <small className="block text-[11.5px] text-mute">No GSTIN saved for this supplier</small>}
        </span>
        <b className="font-tight text-[14px] font-semibold tabular-nums">{inr(bill.claimable)}</b>
      </div>
    </>
  );
}

/** The form runs on the shop's settings as this device saved them: there is no network. */
export function SavedGstSettingsNote() {
  return (
    <div role="status" data-testid="saved-gst-settings" className="mb-3 flex items-start gap-2.5 rounded-xl border border-line bg-tile px-3.5 py-[11px] text-[13px] leading-[1.45] text-body">
      <Info size={14} strokeWidth={2.4} className="mt-0.5 shrink-0" />
      <span className="flex-1">Using this device&apos;s saved GST settings</span>
    </div>
  );
}

/** Board 04: a shop that does not take GST on purchase bills. */
export function NoGstShopBanner({ business, onOpenSettings }) {
  const comp = resolveRegistrationType(business || {}) === REG_TYPES.COMPOSITION;
  return (
    <div data-testid="no-gst-banner" className="mb-3 flex items-start gap-2.5 rounded-xl border border-line bg-tile px-3.5 py-[11px] text-[13px] leading-[1.45] text-body">
      <Info size={14} strokeWidth={2.4} className="mt-0.5 shrink-0" />
      <span className="flex-1">
        {comp
          ? 'Your shop is on the composition scheme, so purchase bills do not ask for GST. Amounts are the bill total as printed.'
          : 'Your shop is set to no GST, so purchase bills do not ask for GST. Amounts are the bill total as printed.'}
      </span>
      <a href="/settings?tab=business" onClick={onOpenSettings}
        className="ml-1 whitespace-nowrap font-tight text-[13px] font-semibold text-ink">Settings › Business</a>
    </div>
  );
}
