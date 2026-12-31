import React, { useCallback, useRef, useState } from 'react';
import { Eye, EyeOff, Lock, ShieldCheck } from 'lucide-react';
import { useAuth } from '../../context/AuthContext';
import { useTenant } from '../../context/TenantContext';
import { PLANS, getRequiredPlan } from '../../lib/tenancy';
import {
  BUSINESS_TYPES, VERTICAL_META, SELLS_LABELS, MODULE_META, kindWords, ownSwitches, switchesFor,
} from '../../lib/verticals';
import { Button } from '../../components/ui/button';
import Dialog from '../../components/ui/Dialog';
import OptionCard, { OptionGroup } from '../../components/ui/OptionCard';
import { Switch } from '../../components/documents/DocParts';
import { TYPE_ICONS, SellsGrid, SoonPill } from '../../components/business/KindParts';
import { PanelHead, Stack, SCard, FormRow, Note, LockPill, useSaveState, SaveMsg } from './parts';

const nameOf = (key) => MODULE_META[key]?.label || key;
const planFor = (key) => {
  const id = getRequiredPlan(MODULE_META[key]?.plan);
  return PLANS[id]?.label || id;
};

const Line = ({ icon: Icon, tone, title, children }) => (
  <div className="flex gap-3 border-t border-sep py-3 first:border-t-0 first:pt-0">
    <Icon size={18} className={`mt-0.5 shrink-0 ${tone}`} aria-hidden="true" />
    <div>
      <b className="block font-tight text-[14px] font-semibold text-ink">{title}</b>
      <div className="text-[13.5px] text-ink-2">{children}</div>
    </div>
  </div>
);

/**
 * Business type & modules (approved settings-04 and industry pictures, stage 1).
 *
 * Two axes meet on this screen, and they are not the same thing:
 *   · the PLAN says what the shop has paid for. Server-enforced. Not editable
 *     here, and a switch cannot buy it.
 *   · the KIND OF BUSINESS and the owner's own switches say which parts of
 *     that a shop wants to see. This screen.
 *
 * The server does both changes (20270312) and the screen shows its answer:
 * before the kind changes, what will show, hide and stay. Owner only.
 */
export default function ModulesPanel() {
  const { currentTenant, businessType, tenantModules, changeBusinessType, setShopSwitch, reloadTenant, isModuleAllowed } = useTenant();
  const { isOwner } = useAuth();
  const [picking, setPicking] = useState(false);
  const [plan, setPlan] = useState(null);       // the server's preview of a change
  const [busyKey, setBusyKey] = useState(null); // the switch being saved

  // After a lost connection: read the shop again and look for what was sent.
  const sent = useRef(null);
  const recheck = useCallback(async () => {
    const saved = !!sent.current?.(await reloadTenant());
    if (saved) setPlan(null);
    return saved;
  }, [reloadTenant]);
  const kind = useSaveState({ recheck });
  const look = useSaveState();
  const flip = useSaveState({ recheck });

  const sells = businessType === 'RETAIL' ? currentTenant?.sells ?? null : null;
  const now = kindWords(businessType, sells);

  if (!isOwner) {
    return (
      <div>
        <PanelHead title="Business type & modules" sub="Which parts of the app this shop uses." />
        <Stack>
          <SCard title="Business type & modules" sub="Only the account owner can change these.">
            <FormRow label="Kind of business" text>{now}</FormRow>
          </SCard>
        </Stack>
      </div>
    );
  }

  const own = ownSwitches(currentTenant);
  const keeps = !!VERTICAL_META[businessType]?.soon;   // Services or Restaurant: cannot be chosen again

  // Ask first: nothing is written until Change.
  const preview = async (type, what = null) => {
    if (look.busy || (type === businessType && what === sells)) { setPicking(false); return; }
    kind.clear(); flip.clear();
    let answer = null;
    const ok = await look.run(async () => {
      const res = await changeBusinessType(type, what);
      answer = res.data;
      return res;
    }, '');
    if (ok) { setPicking(false); setPlan(answer); }
  };

  const change = async () => {
    const { type, sells: what } = plan;
    sent.current = (t) => t?.business_type === type && (t?.sells ?? null) === (what ?? null);
    const ok = await kind.run(() => changeBusinessType(type, what, true), `Changed. This is a ${kindWords(type, what)} now.`);
    if (ok) setPlan(null);
  };

  const toggle = async (key, on) => {
    if (busyKey) return;
    setBusyKey(key);
    kind.clear();
    sent.current = (t) => t?.modules?.[key] === on;
    try {
      let answer = null;
      const ok = await flip.run(async () => {
        const res = await setShopSwitch(key, on);
        answer = res.data;
        return res;
      }, '');
      if (ok) {
        const beyond = answer?.needs_plan?.includes(key);
        flip.setOk(`${nameOf(key)} is ${answer?.on ? 'on' : 'off'}.${beyond ? ` It needs the ${planFor(key)} plan to show.` : ''}`);
      }
    } finally {
      setBusyKey(null);
    }
  };

  const withPlan = (key) => `${nameOf(key)}${plan?.needs_plan?.includes(key) ? ` (needs the ${planFor(key)} plan)` : ''}`;
  const planTitle = plan && (plan.type === businessType
    ? `Change what you sell to ${SELLS_LABELS[plan.sells] || 'not chosen'}?`
    : `Change to ${kindWords(plan.type, plan.sells)}?`);

  return (
    <div>
      <PanelHead title="Business type & modules" sub="Which parts of the app this shop uses." />
      <Stack>
        {keeps ? (
          <Note>
            <b className="font-semibold text-ink">Your shop keeps {VERTICAL_META[businessType].label}.</b> It works as before. New shops cannot choose it yet.
            If you change to another kind, you cannot come back to {VERTICAL_META[businessType].label} for now.
          </Note>
        ) : businessType === 'RETAIL' && !sells && (
          <Note><b className="font-semibold text-ink">Nothing has changed in your shop.</b> Choose what you sell only if you want a shorter menu.</Note>
        )}

        <SCard pad title="Kind of business" sub="Changes what the menu shows. No data is deleted."
          footer={(kind.ok || (look.error && !picking)) && <SaveMsg state={kind.ok ? kind : look} noun="change" />}>
          <OptionGroup className="sm:grid-cols-2" aria-label="Kind of business">
            {BUSINESS_TYPES.map((id) => (VERTICAL_META[id].soon && id !== businessType ? (
              <div key={id} role="radio" aria-disabled="true" aria-checked="false" className="flex items-center gap-2.5 rounded-xl bg-tile px-3 py-[11px]">
                <span className="text-mute [&_svg]:size-[18px]">{TYPE_ICONS[id]}</span>
                <b className="flex-1 font-tight text-[13.5px] font-semibold text-body">{VERTICAL_META[id].label}</b>
                <SoonPill />
              </div>
            ) : (
              <OptionCard key={id} title={VERTICAL_META[id].label} hint={VERTICAL_META[id].tagline} icon={TYPE_ICONS[id]}
                selected={businessType === id} disabled={look.busy} onClick={() => { if (id !== businessType) preview(id); }} />
            )))}
          </OptionGroup>
          {businessType === 'RETAIL' && (
            <div className="mt-4 flex items-center justify-between gap-4 border-t border-sep pt-3.5">
              <div>
                <b className="block font-tight text-[13.5px] font-semibold text-ink">What you sell</b>
                <small className="text-[12px] text-mute">{SELLS_LABELS[sells] || 'Not chosen'}</small>
              </div>
              <Button variant="outline" size="sm" onClick={() => { look.clear(); setPicking(true); }}>{sells ? 'Change' : 'Choose'}</Button>
            </div>
          )}
        </SCard>

        <SCard title="Modules" sub="Switch one off to hide it. Nothing is deleted."
          footer={(flip.error || flip.ok) && <SaveMsg state={flip} noun="switch" />}>
          {switchesFor(currentTenant).map((key) => {
            const meta = MODULE_META[key];
            // A switch the plan does not cover would look like it worked and
            // then change nothing, so it is shown locked with the plan that
            // would unlock it.
            const planned = isModuleAllowed(meta.plan);
            return (
              <FormRow key={key} label={meta.label} hint={meta.help}>
                <div className="flex items-center gap-2 pt-0.5" aria-busy={busyKey === key}>
                  {planned
                    ? <Switch checked={!!tenantModules[key]} label={meta.label} onChange={(v) => toggle(key, v)} />
                    : <LockPill>Needs {planFor(key)}</LockPill>}
                  {planned && key in own && (
                    <span className="ml-2 rounded-pill bg-amber-soft px-2 py-0.5 font-tight text-[11px] font-semibold text-amber-text">You changed this</span>
                  )}
                </div>
              </FormRow>
            );
          })}
        </SCard>
      </Stack>

      <Dialog open={picking} onClose={() => setPicking(false)} width={520} title="What do you sell?" subtitle="Pick the closest one. You see what changes first.">
        <SellsGrid value={sells} disabled={look.busy} onPick={(id) => preview('RETAIL', id)} />
        {look.error && <div className="mt-3"><SaveMsg state={look} noun="change" /></div>}
      </Dialog>

      <Dialog open={!!plan} onClose={() => { if (!kind.busy) { setPlan(null); kind.clear(); } }} width={480} title={planTitle}
        subtitle={`${currentTenant?.name || 'Your shop'} is a ${now} now.`}
        footer={<>
          <Button variant="secondary" disabled={kind.busy} onClick={() => { setPlan(null); kind.clear(); }}>Keep as it is</Button>
          <Button onClick={change} disabled={kind.busy || !!plan?.blocked}>{kind.busy ? 'Changing…' : 'Change'}</Button>
        </>}>
        {plan && (
          <>
            {plan.blocked && <Line icon={Lock} tone="text-amber-text" title="This cannot be changed yet">{plan.blocked.message}</Line>}
            {plan.show.length > 0 && <Line icon={Eye} tone="text-good-text" title="Will show">{plan.show.map(withPlan).join(', ')}</Line>}
            {plan.hide.length > 0 && <Line icon={EyeOff} tone="text-mute" title="Will hide">{plan.hide.map(nameOf).join(', ')}</Line>}
            {!plan.show.length && !plan.hide.length && <Line icon={Eye} tone="text-mute" title="The menu stays the same">Nothing is shown or hidden by this change.</Line>}
            {plan.set_by_owner.length > 0 && (
              <Line icon={Lock} tone="text-amber-text" title="Stays as you set it">
                {plan.set_by_owner.map((k) => `${nameOf(k)}: ${plan.modules[k] ? 'on' : 'off'}`).join(', ')}
              </Line>
            )}
            <Line icon={ShieldCheck} tone="text-good-text" title="No data is deleted">
              Products, bills, clients and stock stay.{' '}
              {keeps && plan.type !== businessType
                ? <b className="font-semibold">You cannot come back to {VERTICAL_META[businessType].label} for now.</b>
                : 'You can change back any time.'}
            </Line>
            {kind.error && <div className="mt-3"><SaveMsg state={kind} noun="change" /></div>}
          </>
        )}
      </Dialog>
    </div>
  );
}
