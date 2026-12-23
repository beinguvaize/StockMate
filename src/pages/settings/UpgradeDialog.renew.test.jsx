import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * Renew from the plan-ended poster (frame 04): the picker opens with the last
 * plan picked and its price already shown, marked "Your last plan". The
 * payment calls come in through the `api` prop, so nothing here touches the
 * network or Razorpay.
 */
const { default: UpgradeDialog } = await import('./UpgradeDialog.jsx');
const { TenantContext } = await import('../../context/TenantContext.jsx');
const { AuthContext } = await import('../../context/AuthContext.jsx');

const tenant = { id: 't1', name: 'Sample Shop', plan: 'PRO', plan_paid_until: '2026-12-14T00:00:00Z' };
const quote = (plan) => ({ plan, kind: 'new', list_price_paise: 299900, amount_paise: 299900, valid_until: '2027-12-17' });

describe('UpgradeDialog: renew with the last plan picked', () => {
  let dom; let root; let act;
  const text = () => dom.document.body.textContent;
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

  const mount = async (props, roles = ['OWNER']) => {
    await act(async () => {
      root.render(
        <TenantContext.Provider value={{ currentTenant: tenant, reloadTenant: async () => {} }}>
          <AuthContext.Provider value={{ currentUser: { roles } }}>
            <UpgradeDialog open onClose={() => {}} title="Renew plan" {...props} />
          </AuthContext.Provider>
        </TenantContext.Provider>,
      );
    });
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });
  };

  it('owner: asks the price of the last plan once and shows it, marked', async () => {
    const api = { onlinePaymentAvailable: vi.fn(async () => true), getPlanQuote: vi.fn(async (p) => quote(p)), setPlanAfterPeriod: vi.fn(), startCheckout: vi.fn() };
    await mount({ preselect: 'PRO', api });
    expect(api.getPlanQuote).toHaveBeenCalledTimes(1);
    expect(api.getPlanQuote).toHaveBeenCalledWith('PRO');
    expect(text()).toContain('Renew plan');
    expect(text()).toContain('Your last plan');
    expect(text()).toContain('Pay ₹2,999');
    expect(api.startCheckout).not.toHaveBeenCalled();
  });

  it('no preselect: nothing is priced until a plan is chosen', async () => {
    const api = { onlinePaymentAvailable: vi.fn(async () => true), getPlanQuote: vi.fn(async (p) => quote(p)), setPlanAfterPeriod: vi.fn(), startCheckout: vi.fn() };
    await mount({ api });
    expect(api.getPlanQuote).not.toHaveBeenCalled();
    expect(text()).not.toContain('Your last plan');
  });

  it('staff: online payment is never asked for, so nothing is priced', async () => {
    const api = { onlinePaymentAvailable: vi.fn(async () => true), getPlanQuote: vi.fn(async (p) => quote(p)), setPlanAfterPeriod: vi.fn(), startCheckout: vi.fn() };
    await mount({ preselect: 'PRO', api }, ['STAFF']);
    expect(api.onlinePaymentAvailable).not.toHaveBeenCalled();
    expect(api.getPlanQuote).not.toHaveBeenCalled();
    expect(text()).not.toContain('Pay ₹');
  });

  it('renewing, payment not open for this shop: no Pay button, "Paid plans open soon"', async () => {
    const api = { onlinePaymentAvailable: vi.fn(async () => false), getPlanQuote: vi.fn(async (p) => quote(p)), setPlanAfterPeriod: vi.fn(), startCheckout: vi.fn() };
    await mount({ preselect: 'PRO', renewing: true, api });
    expect(api.getPlanQuote).not.toHaveBeenCalled();
    expect(text()).not.toContain('Pay ₹');
    expect(text()).toContain('Paid plans open soon. Contact us to renew.');
    expect(text()).toContain('Contact sales');
  });

  it('rows name no unshipped feature', async () => {
    const api = { onlinePaymentAvailable: vi.fn(async () => true), getPlanQuote: vi.fn(async (p) => quote(p)), setPlanAfterPeriod: vi.fn(), startCheckout: vi.fn() };
    await mount({ api });
    expect(text()).not.toMatch(/API access/i);
    expect(text()).toContain('audit log, barcode labels');
  });
});
