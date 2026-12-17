import React, { useId, useRef } from 'react';
import { createPortal } from 'react-dom';
import {
  Lock, X, Receipt, Package, Wallet, BarChart3, MonitorSmartphone, CloudUpload,
  Check, ShieldCheck, Crown, UserRound,
} from 'lucide-react';
import { useDialogClose } from '../../hooks/useDialogClose';
import { useFocusTrap } from '../../hooks/useFocusTrap';
import { endedLine, planOffer, posterBenefits } from '../../lib/planLock';

/**
 * The ONE renew poster (approved mockup mockups/subscription-lock, frames 02,
 * 06, 08). Phone width: one column, a tall sheet. 768px and up: the wide
 * two-column advert.
 *
 * Owner: last plan with its yearly price (the price paid, no GST line),
 * Renew now, Compare all plans, Not now. While online payment is off
 * (payOn false, also before the answer arrives) nothing promises payment:
 * step 2 and the trust line say "Contact us · We set up your renewal" and
 * the button reads "Contact us to renew".
 * Staff: who can renew, no price, no pay button; OK closes.
 *
 * A real dialog: labelled by its headline, focus kept inside, Esc / X /
 * Not now close it, focus goes back to whatever opened it.
 */
const ICONS = { bills: Receipt, stock: Package, dues: Wallet, gst: BarChart3, devices: MonitorSmartphone, backup: CloudUpload };

const ART = `${import.meta.env?.BASE_URL || '/'}images/renew-art.webp`;
const LOGO = `${import.meta.env?.BASE_URL || '/'}logo-clear.png`;

export function RenewPosterBody({ owner, shopName, endedOn, lastPlan, ownerName, payOn = false, onRenew, onCompare, onClose, titleId, ctaRef }) {
  const offer = planOffer(lastPlan);
  const shop = shopName || 'your shop';
  return (
    <>
      <div className="rp-art">
        {/* Loaded only when the poster opens: this element exists only then. */}
        <img src={ART} alt="" loading="lazy" decoding="async" width="1200" height="900" />
        <span className="rp-logo"><img src={LOGO} alt="bookledger" /></span>
      </div>
      <button type="button" className="rp-x" onClick={onClose} aria-label="Close">
        <X aria-hidden="true" />
      </button>
      <div className="rp-head">
        <img className="rp-logo2" src={LOGO} alt="bookledger" />
        <span className="rp-kick"><Lock aria-hidden="true" />{endedLine(endedOn)}</span>
        <h2 id={titleId}>Keep your shop billing <em>without a break</em></h2>
        <p>
          {owner
            ? `Renew and billing opens again on every phone and computer of ${shop}, right away.`
            : `Once the owner renews, billing opens again on every phone, computer and till of ${shop}.`}
        </p>
        {owner && (
          <ol className="rp-steps">
            <li><i>1</i>Pick a plan<small>{offer.label} is ready</small></li>
            {payOn
              ? <li><i>2</i>Pay<small>UPI, card or net banking</small></li>
              : <li><i>2</i>Contact us<small>We set up your renewal</small></li>}
            <li><i>3</i>Billing opens<small>On every device</small></li>
          </ol>
        )}
      </div>
      <div className="rp-ben">
        <div className="rp-bt">RENEWING GIVES YOU BACK</div>
        {posterBenefits(lastPlan).map(({ key, title, sub }) => {
          const Icon = ICONS[key];
          return (
            <div key={key} className="rp-bi">
              <span className="rp-ic"><Icon aria-hidden="true" /></span>
              <div>{title}<small>{sub}</small></div>
            </div>
          );
        })}
      </div>
      <div className="rp-buy">
        {owner ? (
          <>
            <div className="rp-plan">
              <span className="rp-cr"><Crown aria-hidden="true" /></span>
              <div className="rp-nm"><small>YOUR LAST PLAN</small><b>{offer.label}</b><span>{offer.summary}</span></div>
              <div className="rp-pr">
                <b className="tabular-nums">{offer.price}<small> / year</small></b>
                {offer.perDay && <span className="rp-day">{offer.perDay}</span>}
              </div>
            </div>
            <button type="button" ref={ctaRef} className="rp-cta" onClick={onRenew}>{payOn ? 'Renew now' : 'Contact us to renew'}</button>
            <div className="rp-links">
              <button type="button" className="rp-cmp" onClick={onCompare}>Compare all plans</button>
              <button type="button" className="rp-nn" onClick={onClose}>Not now</button>
            </div>
            <div className="rp-trust">
              <div><Check aria-hidden="true" />Your bills, stock and customers are all still here</div>
              {payOn
                ? <div><ShieldCheck aria-hidden="true" />Secure payment by Razorpay</div>
                : <div><ShieldCheck aria-hidden="true" />Contact us · We set up your renewal</div>}
            </div>
          </>
        ) : (
          <>
            <div className="rp-plan">
              <span className="rp-cr"><UserRound aria-hidden="true" /></span>
              <div className="rp-nm">
                <small>ONLY THE OWNER CAN RENEW</small>
                <b>{ownerName || 'The shop owner'}</b>
                <span>Shop owner · {offer.label} plan</span>
              </div>
            </div>
            <p className="rp-ask">Ask the shop owner to renew</p>
            <button type="button" ref={ctaRef} className="rp-cta dark" onClick={onClose}>OK</button>
            <div className="rp-trust">
              <div><Check aria-hidden="true" />Your bills, stock and customers are all still here</div>
            </div>
          </>
        )}
      </div>
    </>
  );
}

export default function RenewPoster({ open, onClose, ...props }) {
  const titleId = useId();
  const boxRef = useRef(null);
  const ctaRef = useRef(null);
  useDialogClose(onClose, { enabled: !!open });
  useFocusTrap(boxRef, { enabled: !!open, initialRef: ctaRef });
  if (!open) return null;
  return createPortal(
    <div className="rp-wrap">
      <div className="rp-scrim m-scrim" onClick={onClose} aria-hidden="true" />
      <div ref={boxRef} role="dialog" aria-modal="true" aria-labelledby={titleId} className="rp m-dialog">
        <RenewPosterBody {...props} onClose={onClose} titleId={titleId} ctaRef={ctaRef} />
      </div>
    </div>,
    document.body,
  );
}

/** "Pro plan active till ...": shown briefly once the lock drops (frame 05). */
export function RenewedPill({ text }) {
  return (
    <div role="status" className="fixed left-1/2 top-4 z-[220] -translate-x-1/2 whitespace-nowrap rounded-full bg-good-soft px-4 py-2 text-[13px] font-semibold text-good shadow-[0_8px_24px_-12px_rgba(17,20,24,0.4)]">
      {text}
    </div>
  );
}
