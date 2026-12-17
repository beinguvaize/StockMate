import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * The one renew poster (mockup subscription-lock, frames 02/06/08), the lock
 * badge and the Lockable wrapper. Static renders pin the copy for owner and
 * staff; a miniDom mount pins the dialog (label, focus, Esc).
 */
globalThis.React = React;
const { renderToStaticMarkup } = await import('react-dom/server');
const { default: RenewPoster, RenewPosterBody } = await import('./RenewPoster.jsx');
const { default: LockBadge, Lockable } = await import('./LockBadge.jsx');
const { PlanLockContext, OPEN } = await import('../../context/planLockState.js');

const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/&amp;/g, '&').replace(/&#x27;/g, "'").replace(/\s+/g, ' ').trim();
const base = { shopName: 'Test Shop', endedOn: '2026-12-14', lastPlan: 'PRO', titleId: 't1', onClose() {}, onRenew() {}, onCompare() {} };
const owner = (p = {}) => renderToStaticMarkup(<RenewPosterBody owner payOn {...base} {...p} />);
const staff = (p = {}) => renderToStaticMarkup(<RenewPosterBody owner={false} ownerName="Ravi Kumar" {...base} {...p} />);

describe('RenewPoster: owner copy, exactly as the mockup', () => {
  it('kicker, headline, line and the three steps', () => {
    const t = text(owner());
    expect(t).toContain('Your plan ended on 14 Dec');
    expect(t).toContain('Keep your shop billing without a break');
    expect(t).toContain('Renew and billing opens again on every phone and computer of Test Shop, right away.');
    expect(t).toContain('1 Pick a plan Pro is ready');
    expect(t).toContain('2 Pay UPI, card or net banking');
    expect(t).toContain('3 Billing opens On every device');
  });
  it('the six things renewing gives back', () => {
    const t = text(owner());
    expect(t).toContain('RENEWING GIVES YOU BACK');
    for (const s of ['Unlimited GST bills Sales and invoices', 'Stock & purchases Every item tracked', 'Customer dues Collect and remind',
      'GST reports GSTR-1 and GSTR-3B', 'Phone, PC and till Till works offline', 'Backed up for you Weekly, kept 90 days']) {
      expect(t).toContain(s);
    }
    expect(t).not.toMatch(/daily backup|every day/i);
  });
  it('Growth on offer: its bill cap, not "unlimited"', () => {
    const t = text(owner({ lastPlan: 'GROWTH' }));
    expect(t).toContain('300 GST bills a month Sales and invoices');
    expect(t).not.toContain('Unlimited GST bills');
  });
  it('last plan with the price paid, no GST line', () => {
    const t = text(owner());
    expect(t).toContain('YOUR LAST PLAN Pro 3 users · unlimited bills ₹2,999 / year About ₹8 a day');
    expect(t).not.toMatch(/\+\s*GST|GST extra|incl\.? GST|excl\.? GST|plus GST|18%/i);
  });
  it('Renew now, Compare all plans, Not now and the two trust lines', () => {
    const t = text(owner());
    expect(t).toContain('Renew now');
    expect(t).toContain('Compare all plans');
    expect(t).toContain('Not now');
    expect(t).toContain('Your bills, stock and customers are all still here');
    expect(t).toContain('Secure payment by Razorpay');
  });
  it('payment off (or not answered yet): nothing promises payment', () => {
    for (const t of [text(owner({ payOn: false })), text(renderToStaticMarkup(<RenewPosterBody owner {...base} />))]) {
      expect(t).toContain('2 Contact us We set up your renewal');
      expect(t).toContain('Contact us to renew');
      expect(t).toContain('Contact us · We set up your renewal');
      expect(t).not.toMatch(/Razorpay|UPI, card|Renew now|\bPay\b/);
    }
  });
  it('a Growth shop is offered Growth', () => {
    expect(text(owner({ lastPlan: 'GROWTH' }))).toContain('YOUR LAST PLAN Growth 1 user · 300 bills a month ₹1,999 / year');
  });
  it('art is lazy and decorative; the close button is named', () => {
    const html = owner();
    expect(html).toMatch(/<img src="[^"]*renew-art\.webp" alt="" loading="lazy"/);
    expect(html).toContain('aria-label="Close"');
    expect(html).toContain('id="t1"');
  });
});

describe('RenewPoster: staff never see a price or a pay button', () => {
  it('who can renew, and the ask', () => {
    const t = text(staff());
    expect(t).toContain('Once the owner renews, billing opens again on every phone, computer and till of Test Shop.');
    expect(t).toContain('ONLY THE OWNER CAN RENEW Ravi Kumar Shop owner · Pro plan');
    expect(t).toContain('Ask the shop owner to renew');
    expect(t).toContain('Your bills, stock and customers are all still here');
  });
  it('no price, no Renew now, no Razorpay, no steps', () => {
    const t = text(staff());
    expect(t).not.toContain('₹');
    expect(t).not.toContain('Renew now');
    expect(t).not.toContain('Compare all plans');
    expect(t).not.toContain('Razorpay');
    expect(t).not.toContain('Pick a plan');
  });
  it('owner name unknown: says the shop owner', () => {
    expect(text(staff({ ownerName: null }))).toContain('ONLY THE OWNER CAN RENEW The shop owner');
  });
});

describe('LockBadge / Lockable', () => {
  const locked = (fn) => ({ locked: true, openPoster: fn, guard: (f) => (...a) => { fn(); return undefined; }, lock: null });
  it('not locked: the action renders byte-for-byte as before (no wrapper, no badge)', () => {
    const btn = <button type="button" className="x" onClick={() => {}}>Add product</button>;
    expect(renderToStaticMarkup(<Lockable>{btn}</Lockable>)).toBe(renderToStaticMarkup(btn));
    expect(renderToStaticMarkup(<LockBadge />)).toBe('');
  });
  it('locked: a badge with a text alternative', () => {
    const html = renderToStaticMarkup(
      <PlanLockContext.Provider value={locked(() => {})}><Lockable><button type="button">Add product</button></Lockable></PlanLockContext.Provider>,
    );
    expect(html).toContain('class="lkb ');
    // The lock is the button's own description (aria-describedby -> the badge text).
    const id = html.match(/<button type="button" aria-describedby="([^"]+)">/)[1];
    expect(html).toContain(`<span class="sr-only" id="${id}">, locked: plan ended</span>`);
    expect(html).toContain('relative inline-flex');
  });
  it('locked, inline (menu rows): the badge sits inside the row, no wrapper', () => {
    const html = renderToStaticMarkup(
      <PlanLockContext.Provider value={locked(() => {})}><Lockable inline><div role="menuitem">Edit</div></Lockable></PlanLockContext.Provider>,
    );
    expect(html).toMatch(/^<div role="menuitem" aria-describedby="([^"]+)">Edit<span class="lkb inline/);
  });
  it('OPEN is what screens get outside the provider', () => {
    const fn = () => 1;
    expect(OPEN.locked).toBe(false);
    expect(OPEN.guard(fn)).toBe(fn);
  });
});

describe('RenewPoster: a real dialog', () => {
  let dom; let root; let act;
  const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
  const find = (pred) => walk(dom.document.body, pred)[0];

  beforeEach(async () => {
    dom = installMiniDom();
    ({ act } = await import('react'));
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
  });
  afterEach(async () => {
    await act(async () => root.unmount());
    dom.cleanup();
  });

  it('closed: nothing is drawn (and the art is not fetched)', async () => {
    await act(async () => { root.render(<RenewPoster open={false} onClose={() => {}} owner {...base} />); });
    expect(find((n) => n.getAttribute?.('role') === 'dialog')).toBeUndefined();
    expect(find((n) => n.tagName === 'IMG')).toBeUndefined();
  });

  it('open: modal, labelled by its headline, Esc closes it', async () => {
    const onClose = vi.fn();
    await act(async () => { root.render(<RenewPoster owner {...base} open onClose={onClose} />); });
    const dlg = find((n) => n.getAttribute?.('role') === 'dialog');
    expect(dlg).toBeDefined();
    expect(dlg.getAttribute('aria-modal')).toBe('true');
    const id = dlg.getAttribute('aria-labelledby');
    const h2 = find((n) => n.tagName === 'H2');
    expect(h2.getAttribute('id')).toBe(id);
    await act(async () => { document.dispatchEvent({ type: 'keydown', key: 'Escape', stopPropagation() {} }); });
    expect(onClose).toHaveBeenCalledTimes(1);
  });
});
