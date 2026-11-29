import React, { useCallback, useEffect, useRef, useState } from 'react';
import { useTenant } from '../../context/TenantContext';
import { Button } from '../../components/ui/button';
import { SCard, FormRow, Note, TextLink, fieldCls } from './parts';
import { rereadSaved } from './lib/reread';
import { classifyWriteFailure } from '../../lib/writeOutcome';
import { INDIAN_STATES, stateCodeFor } from '../../lib/gstStates';
import {
  addressFooterWords, addressFormFrom, addressReadLines, isOlderShopAddress, partsForServer, settingsAddressErrors,
} from '../../lib/setupFlow';
import { cn } from '../../lib/utils';
import { nameBlur } from '../../lib/shopTextStyle';

/**
 * Business → Address, after setup (approved address-01 to 05).
 *
 * Read view: the parts on three lines as the bill prints them (landmark
 * greyed), or an older shop's one line with "City and PIN code not added".
 * Edit: the same five labels and order as first-time setup, plus State (the
 * shop's existing business_profile.state, not a second field), with its own
 * Save address / Cancel. Saved through set_shop_address; the server derives
 * the printed line.
 *
 * Only shown where the server keeps the parts (hasAddressParts); otherwise
 * the Business page keeps today's single field.
 */

const PH = {
  plain: { line1: 'Building / shop no. and street', area: 'Area / locality', landmark: 'Landmark', city: 'City', pin: 'PIN code' },
  older: { line1: '', area: 'e.g. Jayanagar', landmark: 'Near a temple, school or bus stop', city: 'e.g. Bengaluru', pin: 'e.g. 560001' },
};

const badCls = 'shadow-[inset_0_0_0_1.5px_#E7A3A3] bg-[#FFFBFB] focus:shadow-[inset_0_0_0_1.5px_#E7A3A3]';
const selectCls = cn(fieldCls, 'appearance-none pr-8 bg-[length:14px] bg-[right_10px_center] bg-no-repeat cursor-pointer',
  "bg-[url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%235F646B' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M6 9l6 6 6-6'/%3E%3C/svg%3E\")]");

const Lbl = ({ htmlFor, children, optional }) => (
  <label htmlFor={htmlFor} className="mb-1.5 flex items-baseline gap-1.5 font-tight text-[12.5px] font-semibold text-ink-2">
    {children}
    {optional && <em className="font-inter text-[12px] font-medium not-italic text-mute">Optional</em>}
  </label>
);

const Under = ({ id, error, hint }) => (
  error
    ? <span id={id} className="mt-[5px] block text-[12px] font-medium text-[#b91c1c]">{error}</span>
    : hint ? <span className="mt-[5px] block text-[12px] text-mute">{hint}</span> : null
);

/** The parts as the row stores them: tidy, empty as null (for the re-read). */
const sentRow = (parts, state) => {
  const p = partsForServer(parts);
  const n = (v) => (v ? v : null);
  return {
    address_line1: n(p.line1), address_area: n(p.area), address_landmark: n(p.landmark),
    address_city: n(p.city), address_pin: n(p.pin), state: state || null, state_code: stateCodeFor(state) || null,
  };
};

/**
 * The Business details card with the address row in it. `children` are the
 * card's other rows (name, phone and email), which stay part of the page's
 * one "Save settings"; the footer belongs to the address while it is being
 * edited or has just been saved.
 */
export default function BusinessDetailsCard({ children, startEditing = false }) {
  const { currentTenantId, businessProfile, saveShopAddress, reloadBusinessProfile } = useTenant();
  // startEditing: opens straight on the form (render tests only).
  const [editing, setEditing] = useState(startEditing);
  const [older, setOlder] = useState(() => startEditing && isOlderShopAddress(businessProfile));
  const [parts, setParts] = useState(() => addressFormFrom(businessProfile));
  const [state, setState] = useState(businessProfile?.state || '');
  const [tried, setTried] = useState(false);
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null); // { kind: 'REJECTED'|'UNCONFIRMED'|'NOT_HELD', detail }
  const [saved, setSaved] = useState(false);
  const lastSent = useRef(null);
  const firstRef = useRef(null);

  const check = () => {
    const e = settingsAddressErrors(parts);
    if (!state) e.state = 'Choose the state.';
    return e;
  };
  const errors = tried ? check() : {};
  const nErr = Object.keys(errors).length;

  const open = () => {
    setParts(addressFormFrom(businessProfile));
    setState(businessProfile?.state || '');
    setOlder(isOlderShopAddress(businessProfile));
    setTried(false); setFailure(null); setSaved(false);
    setEditing(true);
  };
  useEffect(() => { if (editing) firstRef.current?.focus(); }, [editing]);

  const cancel = () => { setEditing(false); setFailure(null); setTried(false); };

  const set = (k) => (e) => {
    const v = k === 'pin' ? e.target.value.replace(/\D/g, '').slice(0, 6) : e.target.value;
    setParts((p) => ({ ...p, [k]: v }));
  };

  const save = async () => {
    setTried(true);
    if (Object.keys(check()).length) { setFailure(null); return; }
    setBusy(true); setFailure(null);
    lastSent.current = sentRow(parts, state);
    try {
      const res = await saveShopAddress(partsForServer(parts), { state, stateCode: stateCodeFor(state) });
      if (res?.success) { setEditing(false); setSaved(true); return; }
      const err = res?.error || new Error('The server refused it and gave no reason.');
      console.error('[settings] address save failed', err);
      const f = classifyWriteFailure(err, { noun: 'save' });
      setFailure({ kind: f.kind, detail: f.detail });
    } catch (e) {
      console.error('[settings] address save threw', e);
      const f = classifyWriteFailure(e, { noun: 'save' });
      setFailure({ kind: f.kind, detail: f.detail });
    } finally {
      setBusy(false);
    }
  };

  // "Check again": read the row back and say what the server holds.
  const recheck = useCallback(async () => {
    setBusy(true);
    try {
      const held = await rereadSaved({ table: 'business_profile', idCol: 'tenant_id', id: currentTenantId, sent: lastSent.current });
      if (held) {
        await reloadBusinessProfile();
        setEditing(false); setFailure(null); setSaved(true);
      } else {
        setFailure({ kind: 'NOT_HELD', detail: 'The server does not hold this change. Your typing is kept below.' });
      }
    } catch (e) {
      console.error('[settings] address re-read failed', e);
      setFailure({ kind: 'UNCONFIRMED', detail: String(e?.message || e) });
    } finally {
      setBusy(false);
    }
  }, [currentTenantId, reloadBusinessProfile]);

  // Enter in a field saves the address, never the page's "Save settings".
  const onKeyDown = (e) => {
    if (e.key === 'Enter' && e.target.tagName !== 'TEXTAREA') { e.preventDefault(); save(); }
  };

  // The card's footer belongs to this row while editing or just saved.
  const refused = failure?.kind === 'REJECTED';
  const footer = editing ? (
    <>
      {failure?.kind === 'UNCONFIRMED'
        ? <span className="mr-auto text-[12.5px] font-semibold text-amber-text" role="status">
            Could not confirm the save.{' '}
            <TextLink onClick={recheck} disabled={busy}>Check again</TextLink>
          </span>
        : <span className={cn('mr-auto text-[12.5px]', (nErr || failure) ? 'font-semibold text-[#b91c1c]' : 'text-body')} role={nErr || failure ? 'alert' : undefined}>
            {addressFooterWords({ nErr, failure })}
          </span>}
      <Button variant="secondary" onClick={cancel} disabled={busy}>Cancel</Button>
      <Button onClick={save} disabled={busy}>{busy ? 'Saving…' : (refused || failure?.kind === 'NOT_HELD') ? 'Try again' : 'Save address'}</Button>
    </>
  ) : saved ? (
    <span className="mr-auto text-[12.5px] font-semibold text-[#12803b]" role="status">Address saved. New bills and reprints show this address.</span>
  ) : null;
  const card = (row) => (
    <SCard title="Business details" sub="Printed on every bill and invoice." footer={footer} testId="business-details">
      {children}
      {row}
    </SCard>
  );

  if (!editing) {
    const lines = addressReadLines(businessProfile);
    const line = String(businessProfile?.address ?? '').trim();
    return card(
      <FormRow label="Address" hint="Printed on every bill.">
        {lines ? (
          <div className="text-[13.5px] leading-[1.55] text-ink" data-testid="address-read">
            {lines.first}
            {lines.landmark && <><br /><span className="text-body">{lines.landmark}</span></>}
            {lines.last && <><br />{lines.last}</>}
          </div>
        ) : (
          <div className="text-[13.5px] leading-[1.55] text-ink-2" data-testid="address-read">
            {line || 'Not added yet.'}
            <span className="mt-0.5 block text-[12.5px] text-mute">City and PIN code not added</span>
          </div>
        )}
        <TextLink className="mt-2" onClick={open}>Edit address</TextLink>
      </FormRow>,
    );
  }

  const ph = older ? PH.older : PH.plain;
  const field = (k, extra) => cn(fieldCls, errors[k] && badCls, extra);
  const aria = (k) => ({ 'aria-invalid': errors[k] ? true : undefined, 'aria-describedby': errors[k] ? `adr-${k}-err` : undefined });

  return card(
    <FormRow label="Address" hint="Printed on bills in this order.">
      <div className="grid max-w-[560px] gap-3" onKeyDown={onKeyDown}>
        {older && !failure && (
          <Note tone="am">
            <b className="font-semibold">Add City and PIN code.</b> They are needed for e-way bills. Your old address is kept as it was, in the first line below. Change it only if you want to.
          </Note>
        )}
        {(refused || failure?.kind === 'NOT_HELD') && (
          <Note tone="rd" role="alert">
            <b className="font-semibold">Address not saved.</b>{' '}
            {refused
              ? <>The server said: “{failure.detail}” {/owner/i.test(failure.detail) && 'Ask the owner to make this change, or sign in as the owner. '}Your typing is kept below.</>
              : failure.detail}
          </Note>
        )}
        <div>
          <Lbl htmlFor="adr-line1">Building / shop no. and street</Lbl>
          {older
            ? <textarea id="adr-line1" onBlur={nameBlur} ref={firstRef} rows={2} value={parts.line1} onChange={set('line1')} disabled={busy} {...aria('line1')}
                className={field('line1', 'h-auto min-h-[56px] resize-none py-[9px] leading-[1.45]')} autoComplete="address-line1" />
            : <input id="adr-line1" onBlur={nameBlur} ref={firstRef} value={parts.line1} onChange={set('line1')} placeholder={ph.line1} disabled={busy} {...aria('line1')}
                className={field('line1')} autoComplete="address-line1" />}
          <Under id="adr-line1-err" error={errors.line1} />
        </div>
        <div>
          <Lbl htmlFor="adr-area">Area / locality</Lbl>
          <input onBlur={nameBlur} id="adr-area" value={parts.area} onChange={set('area')} placeholder={ph.area} disabled={busy} {...aria('area')}
            className={field('area')} autoComplete="address-line2" />
          <Under id="adr-area-err" error={errors.area} />
        </div>
        <div>
          <Lbl htmlFor="adr-landmark" optional>Landmark</Lbl>
          <input onBlur={nameBlur} id="adr-landmark" value={parts.landmark} onChange={set('landmark')} placeholder={ph.landmark} disabled={busy}
            className={field('landmark')} />
        </div>
        <div className="grid gap-2.5 sm:grid-cols-[minmax(0,1fr)_150px_minmax(0,1fr)]">
          <div>
            <Lbl htmlFor="adr-city">City</Lbl>
            <input onBlur={nameBlur} id="adr-city" value={parts.city} onChange={set('city')} placeholder={ph.city} disabled={busy} {...aria('city')}
              className={field('city')} autoComplete="address-level2" />
            <Under id="adr-city-err" error={errors.city} />
          </div>
          <div>
            <Lbl htmlFor="adr-pin">PIN code</Lbl>
            <input id="adr-pin" value={parts.pin} onChange={set('pin')} placeholder={ph.pin} disabled={busy} {...aria('pin')}
              inputMode="numeric" maxLength={6} autoComplete="postal-code" className={field('pin', 'tabular-nums tracking-[.04em]')} />
            <Under id="adr-pin-err" error={errors.pin} hint="6 digits, numbers only." />
          </div>
          <div>
            <Lbl htmlFor="adr-state">State</Lbl>
            <select id="adr-state" value={state} onChange={(e) => setState(e.target.value)} disabled={busy} {...aria('state')}
              className={cn(selectCls, errors.state && badCls)}>
              {!state && <option value="">Choose the state</option>}
              {state && !INDIAN_STATES.some((s) => s.name === state) && <option value={state}>{state}</option>}
              {INDIAN_STATES.map((s) => <option key={s.code} value={s.name}>{s.name}</option>)}
            </select>
            <Under id="adr-state-err" error={errors.state} hint="Decides CGST and SGST, or IGST." />
          </div>
        </div>
      </div>
    </FormRow>,
  );
}
