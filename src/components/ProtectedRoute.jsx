import React from 'react';
import { Navigate, useLocation, useParams } from 'react-router-dom';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import { ShieldAlert, Lock, Sparkles, Blocks } from 'lucide-react';
import { getRequiredPlan, PLANS } from '../lib/tenancy';
import { MODULE_META, VERTICAL_META } from '../lib/verticals';
import { RBAC_MODULE_MAP } from '../lib/rbac';
import { canManageUsers } from '../lib/userPermissions';
import PayHistoryOnly from '../pages/payroll/PayHistoryOnly';
import { payrollHistoryPath } from '../lib/payrollHistory';

export function ProtectedRoute({ children, requireGlobalAdmin = false, requireOwner = false }) {
  const { session, currentUser, hasPermission, isOwner, loading: authLoading } = useAuth();
  const { currentTenant, isModuleAllowed, isModuleOn, businessType, loading: tenantLoading } = useTenant();
  const loading = authLoading || tenantLoading;
 const location = useLocation();
 const { tenantSlug } = useParams();

 if (loading) {
 return (
 <div className="flex items-center justify-center h-screen bg-[#141c1a]">
 <div className="flex flex-col items-center gap-4">
 <div className="w-10 h-10 border-4 border-[#38e0a0]/30 border-t-[#38e0a0] rounded-full animate-spin" />
 <span className="text-[#747576] text-xs font-bold">Loading...</span>
 </div>
 </div>
 );
 }

  // Authentication Guard
  if (!session && !currentUser) {
    return <Navigate to="/login" state={{ from: location }} replace />;
  }

  // GLOBAL ADMIN BYPASS: Complete platform sovereignty
  if (currentUser?.roles?.includes('GLOBAL_ADMIN')) return children;

  // Owner-only guard
  if (requireOwner && !isOwner) {
    return (
      <div className="flex flex-col items-center justify-center min-h-[80vh] p-5 animate-in fade-in zoom-in duration-500">
        <div className="glass-panel max-w-[500px] w-full text-center p-6 border-red-500/10">
          <div className="flex justify-center mb-8">
            <div className="bg-red-500/5 p-5 rounded-full text-red-500">
              <Lock size={64} strokeWidth={2.5} />
            </div>
          </div>
          <h2 className="text-4xl font-semibold text-[#111] mb-4 leading-none">Owner Only</h2>
          <p className="text-[10px] font-semibold text-[#747576] opacity-70 mb-10 leading-relaxed max-w-[300px] mx-auto">
            Only the account owner can import data.
          </p>
          <button className="btn-signature w-full h-16 !bg-ink-primary !text-white" onClick={() => window.history.back()}>
            GO BACK
          </button>
        </div>
      </div>
    );
  }

 // Global Admin route guard
 if (requireGlobalAdmin) {
   const roles = currentUser?.roles || [];
   if (!roles.includes('GLOBAL_ADMIN')) {
     return (
       <div className="flex flex-col items-center justify-center min-h-screen p-5 bg-[#141c1a]">
         <div className="glass-panel max-w-[500px] w-full text-center p-6 border-red-500/10">
           <div className="flex justify-center mb-8">
             <div className="bg-red-500/5 p-5 rounded-full text-red-500">
               <ShieldAlert size={64} strokeWidth={2.5} />
             </div>
           </div>
           <h2 className="text-4xl font-semibold text-white mb-4 leading-none">Super Admin Only</h2>
           <p className="text-[10px] font-semibold text-[#747576] opacity-70 mb-10 leading-relaxed">
             This panel is restricted to Global Administrators.
           </p>
           <button 
             className="btn-signature w-full h-16" 
             onClick={() => window.history.back()}
           >
             RETURN TO HUB
           </button>
         </div>
       </div>
     );
   }
   return children;
 }

 // Granular Permission Guard
 const pathSegments = location.pathname.split('/');
 // With tenant routing: /:tenantSlug/:module
 const path = tenantSlug ? pathSegments[2] : pathSegments[1];

 const moduleMap = {
 'inventory': 'inventory',
 'sales': 'sales',
 'purchases': 'purchases',
 // Orders is its own Pro module in PLANS (and in the server's plan_modules);
 // mapping it to 'sales' let a Free or Growth shop open /orders by URL.
 'orders': 'orders',
 'expenses': 'expenses',
 'clients': 'clients',
  'suppliers': 'suppliers',
  'payroll': 'payroll',
  'daybook': 'daybook',
  'vehicles': 'vehicles',
  'reports': 'reports',
  'users': 'users',
  'settings': 'settings',
  'invoices': 'invoices',   // STARTER+ (all plans); ensures route is gated, not bypassed
  'audit-log': 'audit-log', // ENTERPRISE-only
  // These routes had NO entry here, so the plan gate never ran for them and any
  // tenant could open them by typing the URL -- the nav hid the link, which is
  // not the same as blocking the page.
  'accounts': 'accounts',
  'estimates': 'estimates',
  'manufacturing': 'manufacturing',
  'appointments': 'appointments',
  'kds': 'kds',
  'labels': 'labels',
  // Creating a document is issuing an invoice, so it follows invoices.
  'documents': 'invoices',
  };

 const moduleKey = moduleMap[path];

 // The RBAC module is NOT always the plan module.
 //
 // moduleMap above answers "which plan sells this page", and those keys are
 // per-page: `labels` is its own ENTERPRISE line item. The role matrix speaks a
 // smaller vocabulary -- the job someone does, not the page -- so it has no
 // 'labels', no 'estimates', no 'kds'. Asking it about a page name it does not
 // know means only OWNER and GLOBAL_ADMIN get through, which is how an
 // INVENTORY-role user ended up seeing Labels in the nav (AppLayout gates that
 // link on 'inventory') and then hitting Security Restricted.
 //
 // RBAC_MODULE_MAP carries the nav's key for the paths where the two differ.
 // It lives beside the matrix in src/lib/rbac.js and rbac.test.js pins the two
 // together, because a copy here is what drifted in the first place.
 const rbacKey = RBAC_MODULE_MAP[path] || moduleKey;

 // Vertical-based module gating.
 //
 // AppLayout already hides these nav items when the tenant's vertical has them
 // off -- but hiding a link is not blocking a page, and every one of these was
 // reachable by typing the URL. A retail shop on Pro could open the Kitchen
 // Display. Now that the modules screen lets a shop switch these off, "off"
 // has to mean the page does not open.
 //
 // Only routes AppLayout already gates are listed, so the nav and the router
 // agree and no existing tenant loses a page they can reach today. The keys
 // are the VERTICAL toggle names, which are not always the route name: /kds is
 // the `kot` toggle.
 const verticalMap = {
   'inventory': 'inventory',
   'appointments': 'appointments',
   'manufacturing': 'manufacturing',
   'kds': 'kot',
   'payroll': 'payroll',
   'vehicles': 'vehicles',
 };
 const verticalKey = verticalMap[path];

 if (verticalKey && !isModuleOn(verticalKey)) {
   const meta = MODULE_META[verticalKey] || {};
   const vertical = VERTICAL_META[businessType]?.label || businessType;
   return (
     <div className="flex flex-col items-center justify-center min-h-[80vh] p-5 animate-in fade-in zoom-in duration-500">
       <div className="glass-panel max-w-[500px] w-full text-center p-8 border-accent-signature/10">
         <div className="flex justify-center mb-8">
           <div className="bg-accent-signature/5 p-5 rounded-full text-accent-signature">
             <Blocks size={64} strokeWidth={2} />
           </div>
         </div>
         <h2 className="text-3xl font-bold text-ink-primary mb-2 leading-none font-sora">Module turned off</h2>
         <p className="text-sm font-semibold text-ink-secondary opacity-80 mb-8 leading-relaxed">
           <span className="text-ink-primary font-bold">{meta.label || path}</span> is switched off for this
           business. Nothing has been deleted — the owner can switch it back on
           under Settings → Business type &amp; modules.
         </p>
         <p className="text-xs font-semibold text-ink-secondary opacity-60 mb-8">
           This business is set up as {vertical}.
         </p>
         <a href={`/${tenantSlug || ''}`}
            className="inline-block px-5 py-2.5 rounded-xl bg-ink-primary text-surface text-xs font-bold">
           Back to dashboard
         </a>
       </div>
     </div>
   );
 }

 // Payroll left the shop's plan: past pay runs and payslips stay readable
 // (Director, 17 Dec). /payroll alone, for a login that may view payroll;
 // the history-only page writes nothing. Sub-pages keep the upgrade screen.
 if (moduleKey === 'payroll' && !isModuleAllowed('payroll') && payrollHistoryPath(location.pathname, tenantSlug)
     && hasPermission('payroll', 'view')) {
   return <PayHistoryOnly />;
 }

 // Plan-based module gating
 if (moduleKey && !isModuleAllowed(moduleKey)) {
   const requiredPlan = getRequiredPlan(moduleKey);
   const planConfig = PLANS[requiredPlan];
   return (
     <div className="flex flex-col items-center justify-center min-h-[80vh] p-5 animate-in fade-in zoom-in duration-500">
       <div className="glass-panel max-w-[500px] w-full text-center p-8 border-accent-signature/10">
         <div className="flex justify-center mb-8 relative">
           <div className="bg-accent-signature/5 p-5 rounded-full text-accent-signature">
             <Sparkles size={64} strokeWidth={2} />
           </div>
         </div>
         <h2 className="text-3xl font-bold text-ink-primary mb-2 leading-none font-sora">Upgrade Required</h2>
         <p className="text-sm font-semibold text-ink-secondary opacity-80 mb-8 leading-relaxed">
           The <span className="text-ink-primary font-bold capitalize">{path}</span> module requires the{' '}
           <span className={`inline-flex items-center px-2 py-0.5 rounded-full text-[10px] font-bold ${planConfig?.color || 'bg-blue-50 text-blue-600'}`}>
             {planConfig?.label || requiredPlan}
           </span>{' '}
           plan or higher.
         </p>
         <div className="bg-canvas rounded-2xl p-5 border border-black/5 mb-8 text-left">
           <p className="text-[10px] uppercase tracking-widest text-accent-signature font-bold mb-3">What you get with {planConfig?.label}</p>
           <div className="grid grid-cols-2 gap-2">
             {planConfig?.modules?.filter(m => !['dashboard'].includes(m)).map(m => (
               <div key={m} className="text-xs font-medium text-ink-secondary capitalize flex items-center gap-2">
                 <div className="w-1.5 h-1.5 rounded-full bg-accent-signature"></div>
                 {m.replace('daybook', 'Day Book')}
               </div>
             ))}
           </div>
         </div>
         <a
           href={`mailto:pro@ledgr.pro?subject=${encodeURIComponent(`Upgrade Request: ${currentTenant?.name || ''} — to ${planConfig?.label || 'PRO'}`)}&body=${encodeURIComponent(`Please upgrade my workspace to the ${planConfig?.label || 'PRO'} plan so I can access the ${path} module.`)}`}
           className="btn-signature w-full h-14 !rounded-xl !text-sm flex items-center justify-center"
         >
           UPGRADE TO {planConfig?.label?.toUpperCase() || 'PRO'}
           <div className="icon-nest">
             <Sparkles size={20} />
           </div>
         </a>
       </div>
     </div>
   );
 }

 // RBAC permission guard. Users follows its own rule (lib/userPermissions):
 // STAFF's "view every module" does not open it; a Custom login with the
 // Users switch on does.
 const permitted = rbacKey === 'users'
   ? canManageUsers(currentUser, 'view')
   : hasPermission(rbacKey, 'view');
 if (rbacKey && !permitted) {
 return (
 <div className="flex flex-col items-center justify-center min-h-[80vh] p-5 animate-in fade-in zoom-in duration-500">
 <div className="glass-panel max-w-[500px] w-full text-center p-6 border-red-500/10">
 <div className="flex justify-center mb-8 relative">
 <div className="bg-red-500/5 p-5 rounded-full text-red-500">
 <Lock size={64} strokeWidth={2.5} />
 </div>
 <div className="absolute -bottom-2 right-[30%] bg-white p-2 rounded-full shadow-lg border border-red-100">
 <ShieldAlert size={24} className="text-red-500" />
 </div>
 </div>
 <h2 className="text-4xl font-semibold text-[#111] mb-4 leading-none">Security Restricted</h2>
 <p className="text-[10px] font-semibold text-[#747576] opacity-70 mb-10 leading-relaxed max-w-[300px] mx-auto">
 Your current clearance level does not allow access to the <span className="text-red-500">{path}</span> segment.
 </p>
 <button 
 className="btn-signature w-full h-16 !bg-ink-primary !text-white" 
 onClick={() => window.history.back()}
 >
 RETURN TO HUB
 </button>
 </div>
 </div>
 );
 }

 return children;
}
