/**
 * DEV-ONLY preview of the reports split: /reports-split-preview.html served
 * by `npm run dev`. Not part of the build (vite builds index.html only) and
 * touches no database: the shop, the plan and the login are MOCKED, and the
 * real Reports page is rendered. Only the hub and a locked report are meant
 * to be looked at here (an open report would try to read data).
 *
 *   ?plan=GROWTH|PRO|ENTERPRISE   plan in effect (default GROWTH)
 *   ?tab=BALANCE_SHEET            open a report by link (default: the hub)
 *   ?role=owner|staff             who is looking (default owner)
 */
import React, { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import '../index.css';
import { TenantContext } from '../context/TenantContext';
import { AuthContext } from '../context/AuthContext';
import { PLANS } from '../lib/tenancy';
import Reports from '../pages/Reports';

const q = new URLSearchParams(window.location.search);
const plan = (q.get('plan') || 'GROWTH').toUpperCase();
const role = q.get('role') === 'staff' ? 'STAFF' : 'OWNER';
const tab = q.get('tab');

const tenant = {
  currentTenantId: 'demo', currentTenant: { id: 'demo', name: 'Demo Kirana Store', plan },
  planInEffect: plan, businessProfile: { name: 'Demo Kirana Store', currencySymbol: '₹' },
  isModuleAllowed: (m) => PLANS[plan]?.modules.includes(m),
  isModuleOn: () => true, t: (k) => k,
};
const auth = {
  currentUser: { id: 'u1', name: role === 'OWNER' ? 'Owner' : 'Staff', roles: [role] },
  hasPermission: () => true, hasRole: (r) => r === role,
};

function Frame() {
  return (
    <div className="min-h-screen bg-canvas p-4 sm:p-6">
      <MemoryRouter initialEntries={[tab ? `/reports?tab=${tab}` : '/reports']}>
        <Reports />
      </MemoryRouter>
    </div>
  );
}

createRoot(document.getElementById('root')).render(
  <StrictMode>
    <AuthContext.Provider value={auth}>
      <TenantContext.Provider value={tenant}>
        <Frame />
      </TenantContext.Provider>
    </AuthContext.Provider>
  </StrictMode>,
);
