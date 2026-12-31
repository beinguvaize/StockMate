import React, { lazy, Suspense } from 'react';
import { BrowserRouter, HashRouter, Routes, Route, Navigate, useLocation, useParams, useNavigate } from 'react-router-dom';
import { goHref } from './lib/nav';
import './lib/useLeaveGuard';   // its Back-button listener has to be there before the router's

// Electron loads via file:// — BrowserRouter breaks there, use HashRouter.
const Router = (typeof window !== 'undefined' && window.electron?.isElectron)
  ? HashRouter
  : BrowserRouter;
import { useAuth } from './context/AuthContext';
import { useTenant } from './context/TenantContext';
import { useNotifications } from './context/NotificationContext';
import AppLayout from './components/AppLayout';
import AccountNotProvisioned from './components/AccountNotProvisioned';
import ServerUnreachable from './components/ServerUnreachable';
import { accessFailure } from './lib/serverReach';
import { ProtectedRoute } from './components/ProtectedRoute';
import ErrorBoundary from './components/ErrorBoundary';
import GlobalLoading from './components/GlobalLoading';
import DesktopUpdater from './components/DesktopUpdater';
import ReportIssueButton from './components/ReportIssueButton';

// ── Eager (tiny, needed immediately) ────────────────────────────────────────
import Login   from './pages/Login';
import ResetPassword from './pages/ResetPassword';
import NoAccess from './pages/NoAccess';
import { swUpdater } from './lib/swUpdateInstance';
import { whenIdle } from './lib/idle';
import { watchRefusals } from './lib/refusalNotes';

// ── Lazy (loaded only when route is visited) ─────────────────────────────────
const Dashboard        = lazy(() => import('./pages/Dashboard'));
const CreateDocument   = lazy(() => import('./pages/documents/CreateDocument.jsx'));
const Accounts         = lazy(() => import('./pages/Accounts.jsx'));
const Inventory        = lazy(() => import('./pages/inventory/index.jsx'));
const Sales            = lazy(() => import('./pages/sales/index.jsx'));
const TillBills        = lazy(() => import('./pages/sales/TillBills.jsx'));
const Expenses         = lazy(() => import('./pages/Expenses'));
const SettingsHub      = lazy(() => import('./pages/settings/SettingsHub'));
const SyncDiagnostics  = lazy(() => import('./pages/SyncDiagnostics'));
// Rust core shadow counts: demo shop only, no menu item (lib/rustcore).
const RustCoreDiagnostics = lazy(() => import('./pages/RustCoreDiagnostics'));
const SaaSLogin        = lazy(() => import('./pages/SaaSLogin'));
// Bare-shell print routes consumed by the mobile WebView → printToPdf
// pipeline so phone-printed receipts/invoices match the web pixel-for-
// pixel. No app chrome, no protected wrapper — auth comes from the JWT
// the mobile WebView injects into localStorage before navigation.
const ReceiptEmbed     = lazy(() => import('./pages/embed/ReceiptEmbed'));
const InvoiceEmbed     = lazy(() => import('./pages/embed/InvoiceEmbed'));
const RefundEmbed      = lazy(() => import('./pages/embed/RefundEmbed'));
// Customer-facing UPI QR for dual-monitor POS. Param-only, no auth.
const PayQrScreen      = lazy(() => import('./pages/embed/PayQrScreen'));
const Vehicles         = lazy(() => import('./pages/Vehicles'));
const Clients          = lazy(() => import('./pages/Clients'));
const Reports          = lazy(() => import('./pages/Reports'));
const Orders           = lazy(() => import('./pages/Orders'));
const Payroll          = lazy(() => import('./pages/Payroll'));
const EmployeeProfile  = lazy(() => import('./pages/payroll/EmployeeProfile'));
const DayBook          = lazy(() => import('./pages/DayBook'));
const Purchases        = lazy(() => import('./pages/purchases'));
const Suppliers        = lazy(() => import('./pages/Suppliers'));
const SupplierLedger   = lazy(() => import('./pages/SupplierLedger'));
const Invoices         = lazy(() => import('./pages/Invoices'));
const InvoiceDetail    = lazy(() => import('./pages/invoices/InvoiceDetail'));
const CustomiseInvoice = lazy(() => import('./pages/settings/CustomiseInvoice'));
const Estimates        = lazy(() => import('./pages/Estimates'));
const LabelPrinting    = lazy(() => import('./pages/LabelPrinting'));
const BulkAdd          = lazy(() => import('./pages/BulkAdd'));
const ClientSettlement = lazy(() => import('./pages/ClientSettlement'));
const CashCollection   = lazy(() => import('./pages/CashCollection'));
const AdminPanel       = lazy(() => import('./pages/AdminPanel'));
const TenantSetup      = lazy(() => import('./pages/TenantSetup'));
const SuperAdminPortal = lazy(() => import('./pages/admin/SuperAdminPortal'));
const DataToolsPage    = lazy(() => import('./pages/DataToolsPage'));
const VanSalePage      = lazy(() => import('./pages/VanSalePage'));
const Manufacturing    = lazy(() => import('./pages/Manufacturing'));
const KDS              = lazy(() => import('./pages/KDS'));
const Appointments     = lazy(() => import('./pages/Appointments'));
const AuditLog         = lazy(() => import('./pages/AuditLog'));
const Onboarding       = lazy(() => import('./pages/Onboarding'));

/**
 * GuestRoute: Redirects authenticated users away from the login page.
 */
const GuestRoute = ({ children }) => {
  const { currentUser } = useAuth();
  const { currentTenant, isSyncComplete } = useTenant();

  if (!isSyncComplete) return <GlobalLoading />;

  if (currentUser) {
    if (currentTenant) return <Navigate to="/dashboard" replace />;
    // Authenticated but no workspace yet → send to setup
    return <Navigate to="/welcome" replace />;
  }

  return children;
};

/**
 * AuthRoute: Must be authenticated (but NOT global admin).
 * Used for /welcome — new users setting up their workspace.
 * If user already has a tenant, skip setup and go to dashboard.
 */
const AuthRoute = ({ children }) => {
  const { currentUser, loading, logout } = useAuth();
  const { currentTenant, isSyncComplete } = useTenant();

  if (loading || !isSyncComplete) return <GlobalLoading />;
  if (!currentUser) return <Navigate to="/login" replace />;
  // Signed in, but the database has no profile for this account. Every write
  // would be denied by RLS and silently do nothing, so stop here rather than
  // render an app that looks like it works. See AuthContext for how this state
  // used to be papered over with an invented profile.
  //
  // Only a REMOVED account is turned away here. This route exists for users who
  // have no profile yet — turning them away for the very condition the route is
  // meant to resolve is what broke signup.
  if (currentUser.accountRemoved || currentUser.accountOff) {
    return <AccountNotProvisioned email={currentUser.email} onSignOut={logout} removed={!!currentUser.accountRemoved} off={!!currentUser.accountOff} />;
  }
  // Already has workspace → skip setup
  if (currentTenant) return <Navigate to="/dashboard" replace />;
  return children;
};

/**
 * TenantGate: tenant chrome guard — slugless. Tenant comes from the session
 * (TenantContext); URLs no longer carry the workspace name.
 */
const TenantGate = ({ children }) => {
  const { loading, isSyncComplete } = useTenant();
  if (loading || !isSyncComplete) return <GlobalLoading />;
  return children;
};

/**
 * LegacyRedirect: old /:tenantSlug/* links → slugless path. For global
 * admins the slug is still resolved (deep-link impersonation keeps working).
 */
const LegacyRedirect = () => {
  const { tenantSlug, '*': rest } = useParams();
  const { currentTenant, resolveTenantBySlug } = useTenant();
  const { currentUser } = useAuth();
  const [ready, setReady] = React.useState(false);

  React.useEffect(() => {
    let cancelled = false;
    (async () => {
      if (tenantSlug && currentUser?.roles?.includes('GLOBAL_ADMIN') &&
          currentTenant?.slug !== tenantSlug) {
        await resolveTenantBySlug(tenantSlug);
      }
      if (!cancelled) setReady(true);
    })();
    return () => { cancelled = true; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tenantSlug]);

  if (!ready) return <GlobalLoading />;
  return <Navigate to={`/${rest || 'dashboard'}`} replace />;
};

/**
 * RootRedirect: Sends / to /:tenantSlug/dashboard or /login
 */
const RootRedirect = () => {
  const { currentUser, isSyncComplete: authSyncComplete } = useAuth();
  const { currentTenant, isSyncComplete: tenantSyncComplete } = useTenant();
  
  const isSyncComplete = authSyncComplete && tenantSyncComplete;

  if (!isSyncComplete) return <GlobalLoading />;

  if (currentUser) {
    const userEmail = currentUser.email?.toLowerCase();
    const isGlobalAdmin = currentUser.roles?.includes('GLOBAL_ADMIN') ||
                         userEmail === 'uvaize@hotmail.com' ||
                         userEmail === 'gladmin@ledgrpro.ca';

    if (isGlobalAdmin) return <Navigate to="/nexus-hq" replace />;
    if (currentTenant) return <Navigate to="/dashboard" replace />;
    // Authenticated, no tenant → new signup → workspace setup
    return <Navigate to="/welcome" replace />;
  }

  // Unauthenticated visitor → app sign-in. Marketing lives on ledgrpro.com
  // (the amber site); the app root no longer renders an in-app landing page.
  return <Navigate to="/login" replace />;
};

// One notice after a shop switch when the previous shop's unsent work was kept
// (lib/offline/shopSwitch.js). Persistent until dismissed: it is about bills.
function ShopSwitchNotice() {
  const { shopNotice, clearShopNotice } = useAuth();
  const { addNotification } = useNotifications() || {};
  React.useEffect(() => {
    if (!shopNotice || !addNotification) return;
    addNotification(shopNotice, 'warning', 0);
    clearShopNotice();
  }, [shopNotice, addNotification, clearShopNotice]);
  return null;
}

function AppRoutes() {
  const { isOwner, hasRole, currentUser, logout, loading: authLoading, profileReadFailure, sessionStalled, session, retrySignInCheck } = useAuth();
  const { loading: tenantLoading, tenantReadFailure, currentTenant, retryTenantLoad } = useTenant();
  const [retrying, setRetrying] = React.useState(false);
  const location = useLocation();
  const isWorkspaceSetup = location.pathname === '/welcome';

  React.useEffect(() => {
    if (!currentUser) return;
    // whenIdle, not a bare requestIdleCallback: Safari does not have it, and
    // the bare call crashed the app right after sign-in there.
    return whenIdle(() => {
      Promise.all([
        import('./pages/inventory/index.jsx'),
        import('./pages/sales/index.jsx'),
        import('./pages/Expenses'),
        import('./pages/Clients'),
        import('./pages/DayBook'),
        import('./pages/purchases'),
      ]).catch(() => {});
    });
  }, [!!currentUser]);

  if (authLoading || tenantLoading) return <GlobalLoading />;

  // Signed in, but who you are, or your shop, could not be READ. The server
  // did not answer (a gateway 504 while the database stalled, a stored
  // sign-in whose token could not refresh): "Couldn't reach the server". Or
  // it refused (401/403/42501): "Couldn't check your sign-in". Neither is
  // "not set up", the setup page or an empty shop. Checked before the
  // profileMissing guard below.
  const failure = accessFailure({ session, sessionStalled, currentUser, profileReadFailure, tenantReadFailure, currentTenant });
  if (failure) {
    // Try again re-runs the reads in place; a reload only if that cannot be done.
    const retry = failure.part === 'tenant' ? retryTenantLoad : retrySignInCheck;
    const onRetry = async () => {
      if (typeof retry !== 'function') { window.location.reload(); return; }
      setRetrying(true);
      try { await retry(); } finally { setRetrying(false); }
    };
    return (
      <ServerUnreachable
        kind={failure.kind}
        part={failure.part}
        detail={failure.kind === 'unchecked' ? String(failure.error?.message || '').trim() || null : null}
        retrying={retrying}
        onRetry={onRetry}
        onSignOut={logout}
      />
    );
  }

  // Signed in, but the database has no profile for this account, so RLS denies
  // every write while cached reads still look normal. Caught at the top of the
  // app so no route can render a workspace that cannot save anything.
  //
  // /welcome is the exception, and has to be: a new signup has an auth session
  // and no users row until TenantSetup calls create-tenant, so this guard
  // caught every new customer and showed them "account not provisioned" on the
  // one page that would have provisioned them. Signup could not complete at
  // all. A removed account is still blocked here — that one has a profile and
  // lost it, which is not the same thing as never having had one.
  if (currentUser?.profileMissing && !(isWorkspaceSetup && !currentUser.accountRemoved && !currentUser.accountOff)) {
    return <AccountNotProvisioned email={currentUser.email} onSignOut={logout} removed={!!currentUser.accountRemoved} off={!!currentUser.accountOff} />;
  }

  return (
    <Suspense fallback={<GlobalLoading />}>
    <Routes>
      <Route path="/" element={<RootRedirect />} />
      <Route path="/embed/receipt/:saleId"    element={<ReceiptEmbed />} />
      <Route path="/embed/refund/:refundId"   element={<RefundEmbed />} />
      <Route path="/embed/invoice/:invoiceId" element={<InvoiceEmbed />} />
      <Route path="/embed/payqr"              element={<PayQrScreen />} />
      <Route path="/login" element={<GuestRoute><Login /></GuestRoute>} />
      <Route path="/reset-password" element={<ResetPassword />} />
      <Route path="/register" element={<GuestRoute><SaaSLogin /></GuestRoute>} />
      {/* /welcome — new user signup flow, auth required but NOT global admin */}
      <Route path="/welcome" element={<AuthRoute><TenantSetup /></AuthRoute>} />
      {/* /setup — legacy admin-only tenant provisioning */}
      <Route path="/setup" element={<ProtectedRoute requireGlobalAdmin={true}><TenantSetup /></ProtectedRoute>} />
      <Route path="/no-access" element={<NoAccess />} />
      <Route path="/admin" element={<ProtectedRoute requireGlobalAdmin><AdminPanel /></ProtectedRoute>} />
      <Route path="/nexus-hq" element={<ProtectedRoute requireGlobalAdmin><SuperAdminPortal /></ProtectedRoute>} />

      {/* First-day tasks: a page of its own, no side menu (setup-09 to 13). */}
      <Route path="/onboarding" element={<TenantGate><ProtectedRoute><Onboarding /></ProtectedRoute></TenantGate>} />
      <Route element={<TenantGate><AppLayout /></TenantGate>}>
        <Route path="dashboard" element={<ProtectedRoute><Dashboard /></ProtectedRoute>} />
        <Route path="inventory" element={<ProtectedRoute><Inventory /></ProtectedRoute>} />
        <Route path="vehicles" element={<ProtectedRoute><Vehicles /></ProtectedRoute>} />
        <Route path="vehicles/van-sale" element={<ProtectedRoute><VanSalePage /></ProtectedRoute>} />
        <Route path="manufacturing" element={<ProtectedRoute><Manufacturing /></ProtectedRoute>} />
        <Route path="kds" element={<ProtectedRoute><KDS /></ProtectedRoute>} />
        <Route path="appointments" element={<ProtectedRoute><Appointments /></ProtectedRoute>} />
        <Route path="sales" element={<ProtectedRoute><Sales /></ProtectedRoute>} />
        <Route path="sales/till-bills" element={<ProtectedRoute><TillBills /></ProtectedRoute>} />
        <Route path="expenses" element={<ProtectedRoute><Expenses /></ProtectedRoute>} />
        <Route path="settings" element={<ProtectedRoute><SettingsHub /></ProtectedRoute>} />
        <Route path="settings/invoice" element={<ProtectedRoute><CustomiseInvoice /></ProtectedRoute>} />
        {/* /settings-classic retired — the hub embeds Settings sections directly. */}
        <Route path="sync-diagnostics" element={<ProtectedRoute><SyncDiagnostics /></ProtectedRoute>} />
        <Route path="sync-diagnostics/rust-core" element={<ProtectedRoute><RustCoreDiagnostics /></ProtectedRoute>} />
        <Route path="audit-log" element={<ProtectedRoute><AuditLog /></ProtectedRoute>} />
        <Route path="users" element={<ProtectedRoute><SettingsHub initialTab="users" /></ProtectedRoute>} />
        <Route path="clients" element={<ProtectedRoute><Clients /></ProtectedRoute>} />
        <Route path="reports" element={<ProtectedRoute><Reports /></ProtectedRoute>} />
        <Route path="orders" element={<ProtectedRoute><Orders /></ProtectedRoute>} />
        <Route path="payroll" element={<ProtectedRoute><Payroll /></ProtectedRoute>} />
        <Route path="payroll/employee/:employeeId" element={<ProtectedRoute><EmployeeProfile /></ProtectedRoute>} />
        <Route path="daybook" element={<ProtectedRoute><DayBook /></ProtectedRoute>} />
        <Route path="accounts" element={<ProtectedRoute><Accounts /></ProtectedRoute>} />
        <Route path="purchases" element={<ProtectedRoute><Purchases /></ProtectedRoute>} />
        <Route path="suppliers" element={<ProtectedRoute><Suppliers /></ProtectedRoute>} />
        <Route path="suppliers/ledger/:id" element={<ProtectedRoute><SupplierLedger /></ProtectedRoute>} />
        <Route path="invoices" element={<ProtectedRoute><Invoices /></ProtectedRoute>} />
        <Route path="invoices/:invoiceId" element={<ProtectedRoute><InvoiceDetail /></ProtectedRoute>} />
        {/* Transaction builder (Sales Invoice, Quotation, Payment In, Sales
            Return, Credit Note, Delivery Challan, Proforma). Inside the shell
            since the web redesign (approved invoices-08); same path. */}
        <Route path="documents/new" element={<ProtectedRoute><CreateDocument /></ProtectedRoute>} />
        <Route path="estimates" element={<ProtectedRoute><Estimates /></ProtectedRoute>} />
        <Route path="labels" element={<ProtectedRoute><LabelPrinting /></ProtectedRoute>} />
        <Route path="bulk-add" element={<ProtectedRoute><BulkAdd /></ProtectedRoute>} />
        <Route path="clients/settle/:id" element={<ProtectedRoute><ClientSettlement /></ProtectedRoute>} />
        <Route path="clients/collect"   element={<ProtectedRoute><CashCollection /></ProtectedRoute>} />
        <Route path="data-tools" element={<ProtectedRoute><DataToolsPage /></ProtectedRoute>} />
        <Route path="backup" element={<ProtectedRoute><SettingsHub initialTab="backup" /></ProtectedRoute>} />
      </Route>

      <Route path="*" element={<Navigate to="/" replace />} />
      {/* Legacy workspace-slug URLs → slugless equivalents */}
      <Route path="/:tenantSlug/*" element={<LegacyRedirect />} />
    </Routes>
    </Suspense>
  );
}

// Hide the floating chrome (DesktopUpdater toast + ReportIssueButton)
// on bare embed routes. Mobile's WebPrintService rasterises the
// embed page; floating widgets would otherwise show up in the
// captured PDF and the share preview.
const FloatingChrome = () => {
  const { pathname } = useLocation();
  if (pathname.startsWith('/embed/')) return null;
  return (
    <>
      <DesktopUpdater />
      <ReportIssueButton />
    </>
  );
};

// A new build that arrived mid-session loads at the next screen change, when
// nothing is busy (lib/swUpdate.js). Search and hash changes count: the Sales
// tabs and Reports tabs are query strings.
function UpdateOnScreenChange() {
  const { pathname, search } = useLocation();
  const first = React.useRef(true);
  React.useEffect(() => {
    if (first.current) { first.current = false; return; }
    swUpdater.routeChanged();
  }, [pathname, search]);
  return null;
}

// Desktop Troubleshoot menu (Electron menu bar) → in-app actions.
function TroubleshootListener() {
  const navigate = useNavigate();
  // This component sits outside the providers, so it cannot reach the
  // notification context. It carries its own toast rather than being moved --
  // and rather than calling alert(), which on the desktop build opens an OS
  // dialog titled "cashbook" that has to be dismissed before anything else can
  // be done. A sync finishing is not worth blocking the app for.
  const [toast, setToast] = React.useState(null);
  React.useEffect(() => {
    if (!toast) return;
    const t = setTimeout(() => setToast(null), toast.tone === 'error' ? 8000 : 3500);
    return () => clearTimeout(t);
  }, [toast]);

  // Typed confirmation for Clear Local Data when unsent work would be lost.
  const [typedClear, setTypedClear] = React.useState(null);
  const runClear = React.useCallback(async (typed) => {
    const { guardedClearLocalData } = await import('./lib/offline/clearGuard.js');
    const { outboxSummary, clearOps } = await import('./lib/offline/outbox.js');
    const { clearAll } = await import('./lib/offline/cache.js');
    const res = await guardedClearLocalData({
      readSummary: outboxSummary,
      confirmEmpty: (msg) => confirm(msg),
      typed,
      clear: async () => { await clearOps(); await clearAll(); },
    });
    if (res.cleared) { window.location.reload(); return; }
    if (res.plan.kind === 'refuse') setToast({ msg: res.plan.message, tone: 'error' });
  }, []);

  React.useEffect(() => {
    const api = typeof window !== 'undefined' ? window.electron?.troubleshoot : null;
    if (!api?.onAction) return;
    const off = api.onAction(async ({ action }) => {
      try {
        if (action === 'sync-now') {
          const { syncNow } = await import('./lib/offline/syncEngine.js');
          await syncNow();
          setToast({ msg: 'Sync complete.', tone: 'ok' });
        } else if (action === 'diagnostics') {
          navigate('/sync-diagnostics');
        } else if (action === 'reset-cache') {
          // Guarded: an outbox holding unsent bills is never wiped on one OK.
          // lib/offline/clearGuard.js decides; this is the only caller, and
          // the Electron menu item reaches it through this listener.
          const { clearLocalDataPlan } = await import('./lib/offline/clearGuard.js');
          const { outboxSummary } = await import('./lib/offline/outbox.js');
          let summary = null;
          try { summary = await outboxSummary(); }
          catch (err) { console.error('[troubleshoot] could not read the outbox:', err); }
          const plan = clearLocalDataPlan(summary);
          if (plan.kind === 'refuse') { setToast({ msg: plan.message, tone: 'error' }); return; }
          if (plan.kind === 'typed') { setTypedClear({ message: plan.message, value: '' }); return; }
          await runClear(undefined);
        }
      } catch (err) {
        setToast({ msg: 'Troubleshoot action failed: ' + (err?.message || err), tone: 'error' });
      }
    });
    return off;
  }, [navigate, runClear]);

  if (typedClear) {
    // Same word as lib/offline/clearGuard CLEAR_CONFIRM_WORD (re-checked there).
    const ok = typedClear.value.trim() === 'DELETE';
    return (
      <div className="fixed inset-0 z-[9999] flex items-center justify-center bg-black/40 px-4" role="dialog" aria-modal="true" aria-label="Clear local data">
        <div className="w-full max-w-md rounded-xl bg-white p-5 shadow-xl text-ink-primary">
          <p className="text-[15px] font-semibold mb-2">Unsent work on this computer</p>
          <p className="text-[13px] leading-relaxed mb-3">{typedClear.message}</p>
          <input autoFocus value={typedClear.value}
            onChange={(e) => setTypedClear((t) => ({ ...t, value: e.target.value }))}
            className="w-full rounded-lg border border-black/20 px-3 py-2 text-[14px] mb-3" aria-label="Type DELETE to confirm" />
          <div className="flex justify-end gap-2">
            <button type="button" onClick={() => setTypedClear(null)}
              className="px-3 py-2 rounded-pill border border-black/15 text-[13px] font-medium">Keep them</button>
            <button type="button" disabled={!ok}
              onClick={async () => {
                const v = typedClear.value; setTypedClear(null);
                try { await runClear(v); }
                catch (err) { setToast({ msg: 'Clear Local Data failed: ' + (err?.message || err), tone: 'error' }); }
              }}
              className="px-3 py-2 rounded-pill bg-[color:var(--color-neg)] text-white text-[13px] font-medium disabled:opacity-40">Delete and clear</button>
          </div>
        </div>
      </div>
    );
  }

  if (!toast) return null;
  return (
    <div className="fixed bottom-5 left-1/2 -translate-x-1/2 z-[9999] pointer-events-none">
      <div className={`px-4 py-2.5 rounded-xl text-[13px] font-medium shadow-lg border ${
        toast.tone === 'error'
          ? 'bg-[color:var(--color-neg)] text-white border-black/10'
          : 'bg-ink-primary text-white border-black/10'}`}>
        {toast.msg}
      </div>
    </div>
  );
}

function App() {
  React.useEffect(() => watchRefusals(), []);
  return (
    <Router>
      <ErrorBoundary>
        <ShopSwitchNotice />
        <AppRoutes />
      </ErrorBoundary>
      <TroubleshootListener />
      <FloatingChrome />
      <UpdateOnScreenChange />
    </Router>
  );
}

export default App;
