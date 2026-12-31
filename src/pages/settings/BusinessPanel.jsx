import React, { useCallback, useEffect, useRef, useState } from 'react';
import { useTenant } from '../../context/TenantContext';
import { useAuth } from '../../context/AuthContext';
import { Button } from '../../components/ui/button';
import OptionCard, { OptionGroup } from '../../components/ui/OptionCard';
import { Switch } from '../../components/documents/DocParts';
import { PanelHead, Stack, SCard, FormRow, MaskedInput, fieldCls, useSaveState, SaveMsg } from './parts';
import { businessFormFrom, withCountry } from './lib/settingsLib';
import { resolveRegistrationType } from '../../lib/gstDocument';
import { rereadSaved } from './lib/reread';
import BusinessDetailsCard from './BusinessAddress';
import { hasAddressParts } from '../../lib/setupFlow';
import { cn } from '../../lib/utils';
import { TEXT_STYLES } from '../../lib/textCase';
import { nameBlur, saveShopTextStyle, shopTextStyleSaved, useShopTextStyle } from '../../lib/shopTextStyle';
import { mayHaveCommitted } from '../../lib/serverReach';
import { E_INVOICING_LIVE, E_INVOICING_NOT_YET } from '../../lib/eInvoice';

/**
 * Business (approved settings-03): details, tax and compliance, banking and
 * country. One save for all four cards, through updateBusinessProfile, with
 * the same fields as before.
 *
 * The address (approved address-01 to 05): where the server keeps the parts
 * (20261206, feature-detected from the profile row) it has its own read view
 * and its own Save address, and "Save settings" no longer sends `address` --
 * a stale line sent from here would clear the parts. Elsewhere (a server
 * without the parts) the single field stays exactly as before.
 */

const TAX_MODES = [
  { value: 'EXCLUSIVE', label: 'Tax exclusive', desc: 'Price shown before GST, tax added on top' },
  { value: 'INCLUSIVE', label: 'Tax inclusive', desc: 'Price already includes GST, tax taken out of the total' },
  { value: 'NONE',      label: 'No GST',        desc: 'Not filing GST. Profit counts full amounts' },
];

// Who can claim GST on purchases, and what a bill prints (20270162).
const REG_TYPE_CARDS = [
  { value: 'REGULAR', label: 'Regular', desc: 'Charges GST and claims credit on purchases' },
  { value: 'COMPOSITION', label: 'Composition', desc: 'Pays a flat rate. Bills of supply, no credit on purchases' },
  { value: 'UNREGISTERED', label: 'Not registered', desc: 'No GSTIN. Purchase bills do not ask for GST' },
];

const COUNTRIES = [
  ['United Arab Emirates', 'United Arab Emirates'], ['United States', 'United States'], ['United Kingdom', 'United Kingdom'],
  ['Canada', 'Canada'], ['Australia', 'Australia'], ['India', 'India'],
];
const CURRENCIES = [
  ['INR', 'INR, Indian rupee'], ['AED', 'AED, UAE dirham'], ['USD', 'USD, US dollar'], ['EUR', 'EUR, Euro'], ['GBP', 'GBP, British pound'],
];

const selectCls = cn(fieldCls, 'max-w-[380px] appearance-none pr-8 bg-[length:12px] bg-[right_12px_center] bg-no-repeat',
  "bg-[url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%235F646B' stroke-width='2.4'%3E%3Cpath d='M6 9l6 6 6-6'/%3E%3C/svg%3E\")]");

const SwitchLine = ({ checked, onChange, label, disabled, children }) => (
  <div className="flex items-start gap-3">
    <Switch checked={checked} onChange={onChange} label={label} disabled={disabled} />
    <span className="text-[12.5px] leading-[1.45] text-body">{children}</span>
  </div>
);

export default function BusinessPanel() {
  const { currentTenantId, businessProfile, updateBusinessProfile } = useTenant();
  const withParts = hasAddressParts(businessProfile);
  const [form, setForm] = useState(() => businessFormFrom(businessProfile));
  const dirty = useRef(false);
  const lastSent = useRef(null);

  // Seed again when the profile arrives after first paint (or another device
  // saves), unless the owner has started typing.
  useEffect(() => {
    if (!dirty.current) setForm(businessFormFrom(businessProfile));
  }, [businessProfile]);

  const set = (patch) => { dirty.current = true; setForm((f) => ({ ...f, ...patch })); };

  // Text style lives in the settings table, not business_profile; it rides
  // the same Save so the page keeps one button.
  // Until the owner picks one, the saved style shows (and follows a load).
  // Only the owner or a role with Settings edit may change it -- the same
  // rule the server applies in set_shop_setting -- so for anyone else the
  // control is shown locked rather than failing on Save.
  const auth = useAuth();
  const canEditStyle = !!auth?.hasPermission?.('settings', 'edit');
  const savedStyle = useShopTextStyle();
  const [styleDraft, setStyleDraft] = useState(null);
  const textStyle = styleDraft ?? savedStyle;
  const styleSent = useRef(null);

  // "Check again" after a dropped connection looks at everything that was sent.
  const recheck = useCallback(async () => {
    const profileSaved = await rereadSaved({ table: 'business_profile', idCol: 'tenant_id', id: currentTenantId, sent: lastSent.current });
    if (!profileSaved || !styleSent.current) return profileSaved;
    return shopTextStyleSaved(currentTenantId, styleSent.current);
  }, [currentTenantId]);
  const save = useSaveState({ recheck });

  const onSave = async (e) => {
    e?.preventDefault?.();
    const payload = { ...form };
    if (withParts) delete payload.address;
    lastSent.current = payload;
    styleSent.current = canEditStyle && styleDraft && styleDraft !== savedStyle ? textStyle : null;
    const ok = await save.run(async () => {
      const res = await updateBusinessProfile(payload);
      if (res?.error || res?.success === false) return res;
      if (styleSent.current) {
        const { error } = await saveShopTextStyle(currentTenantId, styleSent.current);
        if (error) {
          const why = error.message || String(error);
          // A dropped connection may have saved it: never say it did not.
          const e = mayHaveCommitted(error)
            ? Object.assign(new Error(`Business details saved. The text style could not be confirmed: ${why}`), { cause: error })
            : Object.assign(new Error(`Business details saved, but the text style was not: ${why}`), { cause: error, reason: error.reason });
          return { success: false, error: e };
        }
      }
      return res;
    }, 'Saved.');
    if (ok) { dirty.current = false; setStyleDraft(null); }
  };

  const detailRows = (
    <>
      <FormRow label="Business name">
        <input required className={cn(fieldCls, 'max-w-[380px] font-semibold')} aria-label="Business name"
          value={form.name} onChange={(e) => set({ name: e.target.value })} placeholder="Business name" />
      </FormRow>
      <FormRow label="Phone and email">
        <div className="grid max-w-[520px] grid-cols-1 gap-2.5 sm:grid-cols-2">
          <input className={fieldCls} aria-label="Contact phone" value={form.phone} onChange={(e) => set({ phone: e.target.value })} placeholder="Phone number" />
          <input type="email" className={fieldCls} aria-label="Official email" value={form.email} onChange={(e) => set({ email: e.target.value })} placeholder="Email address" />
        </div>
      </FormRow>
    </>
  );

  return (
    <form onSubmit={onSave}>
      <PanelHead title="Business" sub="Shop name, contact, tax, bank and currency." />
      <Stack>
        {withParts ? (
          <BusinessDetailsCard>
            {detailRows}
          </BusinessDetailsCard>
        ) : (
          <SCard title="Business details" sub="Printed on every bill and invoice.">
            {detailRows}
            <FormRow label="Address">
              <textarea onBlur={nameBlur} rows={3} aria-label="Business address" value={form.address} onChange={(e) => set({ address: e.target.value })} placeholder="Full address"
                className={cn(fieldCls, 'h-auto min-h-[64px] max-w-[380px] resize-none py-2 leading-[1.45]')} />
            </FormRow>
          </SCard>
        )}

        <SCard title="Tax and compliance" sub={E_INVOICING_LIVE ? 'GST details, how prices carry tax, e-invoicing and stock control.' : 'GST details, how prices carry tax and stock control.'}>
          <FormRow label="GSTIN and PAN" hint="PAN is shown masked.">
            <div className="grid max-w-[520px] grid-cols-1 gap-2.5 sm:grid-cols-2">
              <input className={cn(fieldCls, 'tabular-nums')} aria-label="GSTIN" value={form.gst_no} onChange={(e) => set({ gst_no: e.target.value })} placeholder="GSTIN" />
              <MaskedInput aria-label="PAN number" value={form.pan_no} onChange={(v) => set({ pan_no: v })} placeholder="PAN" />
            </div>
          </FormRow>
          <FormRow label="Tax mode">
            <OptionGroup cols={3} aria-label="Tax mode" className="max-w-[560px]">
              {TAX_MODES.map((o) => (
                <OptionCard key={o.value} title={o.label} hint={o.desc} selected={form.tax_mode === o.value} onClick={() => set({ tax_mode: o.value })} />
              ))}
            </OptionGroup>
            <span className="mt-1.5 block text-[12.5px] text-mute">Applies to all invoices and counter sales. Save to update.</span>
          </FormRow>
          {'gst_registration_type' in form && (
            <FormRow label="GST registration">
              <OptionGroup cols={3} aria-label="GST registration" className="max-w-[560px]">
                {REG_TYPE_CARDS.map((o) => (
                  <OptionCard key={o.value} title={o.label} hint={o.desc}
                    selected={(form.gst_registration_type || resolveRegistrationType({ ...form, gst_registration_type: null })) === o.value}
                    onClick={() => set({ gst_registration_type: o.value })} />
                ))}
              </OptionGroup>
              <span className="mt-1.5 block text-[12.5px] text-mute">
                {form.gst_registration_type
                  ? 'Decides whether purchase bills ask for GST and whether credit is counted. Saved bills keep what they were saved with.'
                  : 'Worked out from the GSTIN and tax mode until you choose one.'}
              </span>
            </FormRow>
          )}
          <FormRow label="E-invoice (IRN)">
            {/* Not available: it cannot be switched on, but a shop that has it on can switch it off.
                What is saved decides, not the form: until it is saved off, invoices are still refused. */}
            <SwitchLine checked={form.auto_irn_enabled} onChange={(v) => set({ auto_irn_enabled: v })} label="Auto-generate IRN for every invoice"
              disabled={!E_INVOICING_LIVE && !businessProfile?.auto_irn_enabled}>
              {!E_INVOICING_LIVE ? `${E_INVOICING_NOT_YET}.${businessProfile?.auto_irn_enabled ? ' While this is on, invoices are refused. Switch this off and save.' : ''}` : <>Auto-generate an IRN for every invoice. Needed once yearly turnover passes ₹5 crore. Each invoice queues a request to the GST portal, fetched later by the worker.</>}
            </SwitchLine>
          </FormRow>
          <FormRow label="Stock control">
            <SwitchLine checked={form.block_negative_stock} onChange={(v) => set({ block_negative_stock: v })} label="Refuse a sale that would take stock below zero">
              Refuse a sale that would take stock below zero. Enforced on the server, so the counter, the phone and a sale that syncs later all obey it. Services are never blocked. Turn on once the shelves are counted: a shop with negative balances today could not bill until they are fixed.
            </SwitchLine>
          </FormRow>
        </SCard>

        <SCard title="Banking and payments" sub="Printed on invoices so clients can pay you.">
          <FormRow label="Bank" hint="Account number is shown masked.">
            <div className="grid max-w-[520px] grid-cols-1 gap-2.5 sm:grid-cols-2">
              <input className={fieldCls} aria-label="Bank name" value={form.bank_name} onChange={(e) => set({ bank_name: e.target.value })} onBlur={nameBlur} placeholder="Bank name" />
              <MaskedInput group aria-label="Account number" value={form.account_no} onChange={(v) => set({ account_no: v })} placeholder="Account number" />
            </div>
          </FormRow>
          <FormRow label="IFSC and UPI ID" hint="The UPI ID makes the pay QR.">
            <div className="grid max-w-[520px] grid-cols-1 gap-2.5 sm:grid-cols-2">
              <input className={cn(fieldCls, 'tabular-nums')} aria-label="IFSC code" value={form.ifsc_code} onChange={(e) => set({ ifsc_code: e.target.value })} placeholder="IFSC" />
              <input className={fieldCls} aria-label="UPI ID" value={form.upi_id} onChange={(e) => set({ upi_id: e.target.value })} placeholder="name@bank" />
            </div>
          </FormRow>
        </SCard>

        <SCard title="Country and currency" sub="Picking India sets rupees."
          footer={<>
            <SaveMsg state={save} noun="change" hint="One save for all four cards." />
            <Button type="submit" disabled={save.busy}>{save.busy ? 'Saving…' : 'Save settings'}</Button>
          </>}>
          <FormRow label="Country">
            <select className={selectCls} aria-label="Country" value={form.country}
              onChange={(e) => { dirty.current = true; setForm((f) => withCountry(f, e.target.value)); }}>
              {!form.country && <option value="">Choose a country</option>}
              {COUNTRIES.map(([v, l]) => <option key={v} value={v}>{l}</option>)}
            </select>
          </FormRow>
          <FormRow label="Currency">
            <select className={selectCls} aria-label="Currency" value={form.currency} onChange={(e) => set({ currency: e.target.value })}>
              {CURRENCIES.map(([v, l]) => <option key={v} value={v}>{l}</option>)}
            </select>
          </FormRow>
          <FormRow label="Text style" hint={canEditStyle
            ? 'How names are written when typed or imported: items, clients, suppliers, staff, places. Email, phone, GSTIN, codes and notes are never changed. Old records stay as they are.'
            : 'Only the shop owner can change this.'}>
            <select className={selectCls} aria-label="Text style" value={textStyle} disabled={!canEditStyle}
              onChange={(e) => setStyleDraft(e.target.value)}>
              {TEXT_STYLES.map((o) => <option key={o.key} value={o.key}>{o.label}</option>)}
            </select>
          </FormRow>
        </SCard>
      </Stack>
    </form>
  );
}
