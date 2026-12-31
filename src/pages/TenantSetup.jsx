import React, { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { supabase } from '../lib/supabase';
import { Check, X, Search, Eye, EyeOff } from 'lucide-react';
import { useAuth } from '../context/AuthContext';
import { goHref } from '../lib/nav';
import { INDIAN_STATES, stateCodeFor } from '../lib/gstStates';
import {
  SETUP_STEPS, SETUP_PLANS as PLANS, canContinue, canCreate, filterStates,
  EMPTY_ADDRESS, joinAddress, addressErrors, partsForServer,
} from '../lib/setupFlow';
import { SetupFrame, StepBar, StepQ, StepNav, navBtn, BigOption, bigBoxCls } from '../components/auth/SetupParts';
import { AuthNote, Hint, Icon, boxCls } from '../components/auth/AuthParts';
import { TYPE_ICONS, SellsGrid } from '../components/business/KindParts';
import { BUSINESS_TYPES, VERTICAL_META, SELLS_LABELS, sellsStartsWith } from '../lib/verticals';
import { PLANS as ALL_PLANS, TRIAL_DAYS, getRequiredPlan } from '../lib/tenancy';
import { cn } from '../lib/utils';

const TRUST = ['60-day free trial', 'No card needed', 'Change plan any time'];

/** setup-05 field: label (optional tag on the right), 50px box, the error under it. */
function AddrField({ id, label, optional, error, className, inputClassName, ...props }) {
  return (
    <div className={cn('mb-3.5', className)}>
      <label htmlFor={id} className="mb-1.5 flex items-baseline justify-between font-tight text-[12.5px] font-semibold text-ink-2">
        {label}
        {optional && <span className="font-inter text-[12px] font-medium text-mute">Optional</span>}
      </label>
      <div className={cn(boxCls(!!error), 'h-[50px]')}>
        <input id={id} aria-invalid={error ? true : undefined} aria-describedby={error ? `${id}-err` : undefined}
          className={cn('min-w-0 flex-1 bg-transparent text-[15px] text-ink outline-none placeholder:text-mute', inputClassName)} {...props} />
      </div>
      {error && <p id={`${id}-err`} className="mt-1 text-[12px] text-bad-text">{error}</p>}
    </div>
  );
}

/** What the chosen goods show and hide; nothing for a kind that changes nothing. */
function StartsWith({ sells }) {
  const { shown, hidden } = sellsStartsWith(sells);
  if (!shown.length && !hidden.length) return null;
  return (
    <>
      <div className="mt-4 rounded-xl bg-tile px-4 py-3 text-[13.5px] text-ink-2">
        <b className="font-semibold">{SELLS_LABELS[sells]} starts with</b>
        {shown.length > 0 && <p className="mt-1.5 flex items-start gap-2"><Eye size={16} className="mt-0.5 shrink-0 text-good-text" aria-hidden="true" />Shown: {shown.join(', ')}</p>}
        {hidden.length > 0 && <p className="mt-1 flex items-start gap-2"><EyeOff size={16} className="mt-0.5 shrink-0 text-mute" aria-hidden="true" />Hidden: {hidden.join(', ')}</p>}
      </div>
      <Hint className="mt-2.5">You can switch any of these back in Settings.</Hint>
    </>
  );
}

/**
 * First-time shop setup (approved setup-01 to 08): one question per step,
 * then "Create my shop". Shop creation is the same single call to the
 * create-tenant function, with the same body, as the old one-page form.
 */
const TenantSetup = () => {
  const [step, setStep] = useState(1); // 1 plan, 2 type, 3 name, 4 phone, 5 address, 6 state
  const [selectedPlan, setSelectedPlan] = useState('GROWTH');
  const [businessType, setBusinessType] = useState('RETAIL'); // industry / vertical
  const [sells, setSells] = useState(null);                  // what a Shop sells; null = skipped
  const [askSells, setAskSells] = useState(false);           // step 2, second question (Shop only)
  const [businessName, setBusinessName] = useState('');
  const [businessPhone, setBusinessPhone] = useState('');
  // The five parts as typed; joined into the one address column only when sent.
  const [address, setAddress] = useState(EMPTY_ADDRESS);
  const [addrTried, setAddrTried] = useState(false); // show messages after the first Continue
  const [businessState, setBusinessState] = useState('');
  const [stateQuery, setStateQuery] = useState('');
  const [isLoading, setIsLoading] = useState(false);
  const [error, setError] = useState(null);
  const { currentUser, logout } = useAuth();
  const navigate = useNavigate();

  const isGlobalAdmin = currentUser?.roles?.includes('GLOBAL_ADMIN');

  const handleSetup = async (e) => {
    e.preventDefault();
    if (!businessName.trim()) return;

    setIsLoading(true);
    setError(null);

    try {
      // Explicitly grab the active session so the Authorization header
      // reaches the edge function. supabase.functions.invoke is supposed
      // to attach this for you, but in some embeds (Electron file://,
      // certain SDK versions) it falls back to the anon key and the
      // function rejects with 401.
      const { data: { session } } = await supabase.auth.getSession();
      if (!session?.access_token) {
        throw new Error('You are not signed in. Please sign in again.');
      }

      // Use a direct fetch so we have full control over the headers.
      const fnUrl = `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/create-tenant`;
      const res = await fetch(fnUrl, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${session.access_token}`,
          'apikey': import.meta.env.VITE_SUPABASE_ANON_KEY,
        },
        body: JSON.stringify({
          businessName: businessName.trim(),
          plan: selectedPlan,
          businessType,
          sells: businessType === 'RETAIL' ? sells : null,
          phone: businessPhone.trim(),
          address: joinAddress(address),
          // The parts themselves (20261206). An older create-tenant ignores
          // the key; the joined line above is what it stores.
          addressParts: partsForServer(address),
          state: businessState,
          stateCode: stateCodeFor(businessState),
        }),
      });
      // A gateway error page is not JSON; keep the status as the reason.
      const data = await res.json().catch(() => null);
      if (res.status === 401) {
        // Session JWT rejected by the edge function. Most often this means
        // the cached supabase session was issued by a different project.
        // Clear it and bounce back to /login so they can get a fresh token.
        await supabase.auth.signOut();
        throw new Error('Session expired. Please sign in again.');
      }
      if (!res.ok) throw new Error(data?.error || `HTTP ${res.status}`);
      if (data?.error) throw new Error(data.error);

      // Redirect to onboarding instead of dashboard directly
      goHref('/onboarding');
    } catch (err) {
      console.error('Setup error:', err);
      setError(err.message || 'Failed to create workspace. Please try again.');
    } finally {
      setIsLoading(false);
    }
  };

  const activePlan = PLANS.find(p => p.id === selectedPlan);
  const form = { plan: selectedPlan, businessType, businessName, businessPhone, address, businessState };
  const total = SETUP_STEPS.length;
  const addrErr = addrTried ? addressErrors(address) : {};
  const setAddr = (k) => (e) => setAddress((a) => ({ ...a, [k]: e.target.value }));
  const next = (e) => {
    if (step === 5 && !canContinue(5, form)) {
      // Say what is wrong and put the cursor on the first field that needs it.
      setAddrTried(true);
      const first = ['line1', 'area', 'city', 'pin'].find((k) => addressErrors(address)[k]);
      if (first) e?.currentTarget?.querySelector?.(`#addr-${first}`)?.focus();
      return;
    }
    // A Shop is asked one thing more, still inside step 2.
    if (step === 2 && businessType === 'RETAIL' && !askSells) { setAskSells(true); return; }
    if (step === 2 && askSells && !sells) return;
    if (canContinue(step, form)) setStep((n) => Math.min(total, n + 1));
  };
  const skipSells = () => { setSells(null); setStep(3); };
  const back = () => {
    setError(null);
    if (step === 2 && askSells) { setAskSells(false); return; }
    setStep((n) => Math.max(1, n - 1));
  };

  // Enter on a step moves on; on the last step it creates the shop.
  const onSubmit = (e) => {
    if (step === total) return handleSetup(e);
    e.preventDefault();
    next(e);
    return undefined;
  };

  const backBtn = <button type="button" onClick={back} disabled={isLoading} className={navBtn('sec')}>Back</button>;
  const continueBtn = <button type="submit" disabled={!canContinue(step, form)} className={navBtn('pri')}>Continue</button>;
  const states = filterStates(stateQuery, INDIAN_STATES);

  return (
    <SetupFrame wide={step === 1} onSignOut={() => logout()} onNexus={isGlobalAdmin ? () => navigate('/nexus-hq') : null}>
      <StepBar step={step} total={total} names={SETUP_STEPS} />
      <form onSubmit={onSubmit} key={step === 2 && askSells ? '2b' : step} className="m-rise">

        {/* setup-01 */}
        {step === 1 && (
          <>
            <StepQ title="Pick a plan to start with" sub="Every plan is free for 60 days. You can change it any time." />
            <div role="radiogroup" aria-label="Plan" className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-4">
              {PLANS.map((plan) => {
                const on = selectedPlan === plan.id;
                return (
                  <button key={plan.id} type="button" data-card role="radio" aria-checked={on} onClick={() => setSelectedPlan(plan.id)}
                    className={cn('m-press rounded-[14px] bg-white p-4 text-left',
                      on ? 'shadow-[inset_0_0_0_2px_var(--color-ink)]' : 'shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile')}>
                    <div className="flex items-center justify-between font-tight text-[13px] font-semibold text-ink">
                      {plan.label}
                      {plan.badge && <span className="rounded-pill bg-amber-soft px-2 py-0.5 font-tight text-[11px] font-semibold text-amber-text">{plan.badge}</span>}
                    </div>
                    <div className="mb-2.5 mt-1.5 font-tight text-[22px] font-semibold tabular-nums tracking-[-0.02em] text-ink">
                      {plan.price}{plan.per && <small className="ml-1 font-inter text-[12.5px] font-medium tracking-normal text-mute">{plan.per}</small>}
                    </div>
                    <Hint className="-mt-1 mb-2.5">{plan.tagline}</Hint>
                    <ul className="grid gap-1.5 text-[12.5px] text-ink-2">
                      {plan.features.map((f) => (
                        <li key={f} className="flex items-start gap-[7px]"><Check size={13} strokeWidth={2.4} className="mt-[3px] shrink-0 text-good-text" aria-hidden="true" />{f}</li>
                      ))}
                      {plan.locked.map((f) => (
                        <li key={f} className="flex items-start gap-[7px] text-faint line-through"><X size={13} strokeWidth={2.4} className="mt-[3px] shrink-0" aria-hidden="true" /><span><span className="sr-only">Not included: </span>{f}</span></li>
                      ))}
                    </ul>
                  </button>
                );
              })}
            </div>
            <div className="mt-[18px] flex flex-wrap justify-center gap-x-[18px] gap-y-2 font-tight text-[12.5px] font-semibold text-body">
              {TRUST.map((t) => (
                <span key={t} className="inline-flex items-center gap-1.5"><Check size={14} strokeWidth={2.4} className="text-good-text" aria-hidden="true" />{t}</span>
              ))}
            </div>
            <StepNav right={<button type="submit" className={navBtn('pri')}>Continue with {activePlan?.label}</button>} />
          </>
        )}

        {/* setup-02 */}
        {step === 2 && !askSells && (
          <>
            <StepQ title="What kind of business is it?" sub="We show only the parts you need." />
            <div role="radiogroup" aria-label="Business type" className="grid gap-2.5">
              {BUSINESS_TYPES.map((id) => (
                <BigOption key={id} selected={businessType === id} onClick={() => setBusinessType(id)}
                  icon={TYPE_ICONS[id]} title={VERTICAL_META[id].label} sub={VERTICAL_META[id].tagline} soon={VERTICAL_META[id].soon} />
              ))}
            </div>
            {businessType === 'WHOLESALE' && (
              <p className="mt-3 rounded-xl bg-amber-soft px-3.5 py-[11px] text-[13px] leading-[1.45] text-amber-text">
                Vehicles and routes are free to use in your {TRIAL_DAYS}-day trial. After that they need the {ALL_PLANS[getRequiredPlan('vehicles')].label} plan.
              </p>
            )}
            <Hint className="mt-2.5">You can change this later in Settings.</Hint>
            <StepNav left={backBtn} right={continueBtn} />
          </>
        )}

        {step === 2 && askSells && (
          <>
            <StepQ title="What do you sell?" sub="Pick the closest one, or skip." />
            <SellsGrid value={sells} onPick={setSells} />
            <StartsWith sells={sells} />
            <StepNav left={backBtn} right={<>
              <button type="button" onClick={skipSells} className={navBtn('sec')}>Skip</button>
              <button type="submit" disabled={!sells} className={navBtn('pri')}>Continue</button>
            </>} />
          </>
        )}

        {/* setup-03 */}
        {step === 3 && (
          <>
            <StepQ title="What is the shop called?" sub="Printed at the top of every bill and invoice." />
            <div className={bigBoxCls}>
              <input aria-label="Business name" value={businessName} onChange={(e) => setBusinessName(e.target.value)}
                placeholder="Business name" required disabled={isLoading} autoFocus
                className="min-w-0 flex-1 bg-transparent outline-none placeholder:text-mute" />
            </div>
            <Hint className="mt-2">Use the name customers know. You can change it in Settings, Business.</Hint>
            <StepNav left={backBtn} right={continueBtn} />
          </>
        )}

        {/* setup-04. Both phone and address print on every GST invoice. Asked
            here rather than left to Settings, where most tenants never went:
            of the first twelve, three had an address and three had a phone. */}
        {step === 4 && (
          <>
            <StepQ title="What number should bills show?" sub="Mobile or landline. Printed on every invoice." />
            <div className={bigBoxCls}>
              <input aria-label="Phone" value={businessPhone} onChange={(e) => setBusinessPhone(e.target.value)}
                type="tel" inputMode="tel" placeholder="98765 43210" required disabled={isLoading} autoFocus
                className="min-w-0 flex-1 bg-transparent outline-none placeholder:text-mute" />
            </div>
            <Hint className="mt-2">Customers call this number. It is not used to sign in.</Hint>
            <StepNav left={backBtn} right={continueBtn} />
          </>
        )}

        {/* setup-05. The five parts are joined in a fixed order into the one
            printed line (joinAddress), and sent as parts too. */}
        {step === 5 && (
          <>
            <StepQ title="Where is the shop?" sub="A GST invoice must show the address." />
            <AddrField id="addr-line1" label="Building / shop no. and street" value={address.line1} onChange={setAddr('line1')}
              error={addrErr.line1} autoComplete="address-line1" disabled={isLoading} autoFocus />
            <AddrField id="addr-area" label="Area / locality" value={address.area} onChange={setAddr('area')}
              error={addrErr.area} autoComplete="address-line2" disabled={isLoading} />
            <AddrField id="addr-landmark" label="Landmark" optional value={address.landmark} onChange={setAddr('landmark')}
              placeholder="Near a temple, school or bus stop" disabled={isLoading} />
            <div className="grid grid-cols-[1fr_140px] items-start gap-3.5 sm:grid-cols-[1fr_200px]">
              <AddrField id="addr-city" label="City" className="mb-0" value={address.city} onChange={setAddr('city')}
                error={addrErr.city} autoComplete="address-level2" disabled={isLoading} />
              <AddrField id="addr-pin" label="PIN code" className="mb-0" value={address.pin} onChange={setAddr('pin')}
                error={addrErr.pin} inputMode="numeric" autoComplete="postal-code" disabled={isLoading}
                inputClassName="tabular-nums tracking-[.04em]" />
            </div>
            <Hint className="mt-1.5 text-right">6 digits, numbers only.</Hint>
            <StepNav left={backBtn} right={<button type="submit" className={navBtn('pri')}>Continue</button>} />
          </>
        )}

        {/* setup-06 / 07 / 08. Picked by name, never typed as a number. The
            state decides CGST+SGST versus IGST and is the first two digits of
            a GSTIN, but no shopkeeper knows their own code, so we show the name
            and derive the code from it. */}
        {step === 6 && (
          <>
            <StepQ title="Which state is the shop in?" sub="Decides CGST and SGST, or IGST, on your bills. Pick the name; we work out the code." />
            <div className={bigBoxCls}>
              <Search size={17} className="shrink-0 text-mute" aria-hidden="true" />
              <input aria-label="Search states" value={stateQuery} onChange={(e) => setStateQuery(e.target.value)}
                placeholder={businessState || 'Search states'} disabled={isLoading} autoFocus
                className="min-w-0 flex-1 bg-transparent outline-none placeholder:text-mute" />
            </div>
            <div role="radiogroup" aria-label="State" className="mt-2.5 grid max-h-[300px] gap-2.5 overflow-y-auto p-0.5">
              {states.map((st) => (
                <BigOption key={st.code} selected={businessState === st.name} disabled={isLoading}
                  onClick={() => setBusinessState(st.name)} title={st.name} sub={`GST state code ${st.code}`} />
              ))}
              {states.length === 0 && <Hint className="py-2">No state matches “{stateQuery}”.</Hint>}
            </div>
            <Hint className="mt-2.5">Your GSTIN starts with this code.</Hint>

            {error && (
              <AuthNote tone="rd" className="mb-0 mt-4">
                <b>The shop was not created.</b> {error} Your answers are kept on this screen.
              </AuthNote>
            )}

            <StepNav left={backBtn} right={(
              <button type="submit" className={navBtn('pri')} disabled={isLoading || !canCreate(form)}>
                {isLoading && <Icon.spinner />}
                {isLoading ? 'Creating your shop…' : error ? 'Try again' : 'Create my shop'}
              </button>
            )} />
            {isLoading && (
              <Hint className="mt-2 text-right" role="status">
                Setting up {businessName.trim()} on the {activePlan?.label} trial. This takes a few seconds.
              </Hint>
            )}
          </>
        )}
      </form>
    </SetupFrame>
  );
};

export default TenantSetup;
