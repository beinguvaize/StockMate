// Plan hierarchy — aligned with web tenancy.js + bookledger.in pricing.
// FREE < GROWTH < PRO < ENTERPRISE.
//
// STARTER is kept here only for a raw caller that has not been through
// Tenant.effectivePlan. That resolves any unrecognised plan — STARTER
// included — to FREE, matching the web and the database's plan gate. Mobile
// used to rank STARTER as GROWTH and offer modules the server then refused
// to write.
const planOrder = {
  'FREE': 0,
  'STARTER': 1, // legacy alias — treated as GROWTH
  'GROWTH': 1,
  'PRO': 2,
  'ENTERPRISE': 3,
};

// ── Plan → modules: a copy of PLANS[*].modules / features in src/lib/tenancy.js ──
// The lists are explicit there (not cumulative), so they are copied whole,
// not as a "minimum plan" ladder: a ladder is how Payroll stayed on Growth
// on the phone after it moved to Pro. test/plan_modules_parity_test.dart
// reads tenancy.js and fails if these drift. The server's plan_modules()
// (20270180) is the real guard for writes; this decides what the phone shows.
const planModules = <String, List<String>>{
  'FREE': ['dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices'],
  'GROWTH': [
    'dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices',
    'purchases', 'suppliers', 'reports', 'estimates',
    'appointments',
  ],
  'PRO': [
    'dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices',
    'purchases', 'suppliers', 'vehicles', 'orders', 'payroll', 'reports',
    'estimates', 'manufacturing', 'accounts',
    'appointments',
  ],
  'ENTERPRISE': [
    'dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices',
    'purchases', 'suppliers', 'vehicles', 'orders', 'payroll', 'reports',
    'estimates', 'manufacturing', 'accounts',
    'appointments', 'kds', 'labels',
    'users', 'settings', 'audit-log',
  ],
};

/// PLANS[*].features in tenancy.js (only the ones the phone asks about are
/// used, but the lists are copied whole for the parity test).
const planFeatures = <String, List<String>>{
  'FREE': [],
  'GROWTH': ['gstr_export', 'offline_30_days'],
  'PRO': ['price_lists', 'wac_costing', 'gstr_export', 'multi_location_inventory', 'offline_30_days', 'reports_detailed'],
  'ENTERPRISE': ['price_lists', 'wac_costing', 'gstr_export', 'multi_location_inventory', 'api_access', 'white_label', 'priority_support', 'offline_30_days', 'reports_detailed'],
};

/// Self-service on every plan (tenancy.js SELF_SERVICE_MODULES).
const selfServiceModules = {'settings', 'users'};

/// Ladder order, for "needs the X plan" wording only.
const planLadder = ['FREE', 'GROWTH', 'PRO', 'ENTERPRISE'];

/// Phone feature keys that are PLANS features, not modules.
const _featureFlags = <String, String>{'gstr': 'gstr_export'};

/// Mobile feature key → web module key alias map.
/// Keys that don't appear here map 1:1.
const _featureToModuleKey = <String, String>{
  'logistics': 'vehicles',
  'pos': 'sales',
  'hr': 'payroll',       // mobile legacy key → web module key
  'audit_log': 'audit-log',
};

String _toModuleKey(String feature) => _featureToModuleKey[feature] ?? feature;

final Set<String> _planGatedModules = {for (final l in planModules.values) ...l};

String _planKey(String plan) {
  final p = plan.toUpperCase();
  if (p == 'STARTER') return 'GROWTH'; // PLANS.STARTER = PLANS.GROWTH
  return planModules.containsKey(p) ? p : 'FREE';
}

/// Does [plan] include [feature]? Same answer as the web's tenantHasModule:
/// the plan's own list, or Payroll on Growth while the shop keeps it
/// ([payrollKept], see TenantContext.payrollKept). A key no plan lists
/// (a phone-only tab) is not plan-gated.
bool planAllows(String feature, String plan, {bool payrollKept = false}) {
  final key = _planKey(plan);
  final flag = _featureFlags[feature];
  if (flag != null) return planFeatures[key]!.contains(flag);
  final module = _toModuleKey(feature);
  if (selfServiceModules.contains(module)) return true;
  if (!_planGatedModules.contains(module)) return true;
  if (planModules[key]!.contains(module)) return true;
  return module == 'payroll' && payrollKept;
}

/// Faithful port of the web `hasPermission(moduleKey, action)` function.
/// No plan check — pure role/permission logic.
///
/// [moduleKey]   — the web module key (already aliased before calling)
/// [action]      — 'view' or 'edit'
/// [roles]       — list of role strings from the user record
/// [permissions] — optional granular permissions map: { moduleKey: { 'view': bool, 'edit': bool } }
bool hasModulePermission(
  String moduleKey,
  String action, {
  required List<String> roles,
  Map<dynamic, dynamic>? permissions,
}) {
  if (roles.contains('GLOBAL_ADMIN')) return true;
  if (roles.contains('OWNER')) return true;

  if (roles.contains('STAFF')) {
    if (action == 'view') return true;
    return ['sales', 'clients', 'daybook'].contains(moduleKey);
  }

  if (roles.contains('SALES')) {
    return ['sales', 'clients', 'daybook'].contains(moduleKey);
  }

  if (roles.contains('INVENTORY')) {
    return ['inventory', 'purchases', 'suppliers'].contains(moduleKey);
  }

  if (roles.contains('DRIVER')) {
    return ['vehicles', 'sales'].contains(moduleKey);
  }

  // CUSTOM / other roles — check granular permissions object
  if (permissions != null) {
    final modulePerms = permissions[moduleKey];
    if (modulePerms is Map) {
      final val = modulePerms[action];
      return val == true;
    }
  }

  return false;
}

/// Faithful port of the web `hasRole(role)` function.
/// GLOBAL_ADMIN always returns true; otherwise checks exact role membership.
bool hasRole(String role, List<String> roles) {
  if (roles.contains('GLOBAL_ADMIN')) return true;
  return roles.contains(role);
}

/// Returns true if the user can access [feature] for 'view' action AND edit if specified.
///
/// Checks plan gating first (unchanged), then applies the full web role matrix
/// for the 'view' action via [hasModulePermission].
bool canAccess(
  String feature, {
  required List<String> roles,
  required String plan,
  Map<dynamic, dynamic>? permissions,
  bool payrollKept = false,
}) {
  if (!planAllows(feature, plan, payrollKept: payrollKept)) return false;

  // Role/permission check using web matrix (view action)
  final moduleKey = _toModuleKey(feature);
  return hasModulePermission(
    moduleKey,
    'view',
    roles: roles,
    permissions: permissions,
  );
}

/// Whether a menu, drawer or shell may OPEN [feature]'s screen. The same as
/// [canAccess], except Payroll: off the plan it still opens, because
/// HRScreen then shows the read-only pay history (Director, 17 Dec), so only
/// the login's own payroll view permission decides.
bool canOpen(
  String feature, {
  required List<String> roles,
  required String plan,
  Map<dynamic, dynamic>? permissions,
  bool payrollKept = false,
}) {
  if (feature == 'payroll') {
    return hasModulePermission('payroll', 'view', roles: roles, permissions: permissions);
  }
  return canAccess(feature, roles: roles, plan: plan, permissions: permissions, payrollKept: payrollKept);
}

/// Returns true if the user can write to [feature].
/// Uses the web role matrix; [action] is 'edit' unless a caller needs the
/// finer 'create' / 'delete' verbs the web matrix also accepts. The role
/// templates treat every non-view action alike, so the verb only changes the
/// answer for a CUSTOM role, whose granular permissions map is keyed by it —
/// exactly as `hasPermission(moduleKey, action)` behaves on the web.
/// No plan check (caller should use canAccess for plan gate).
bool canEdit(
  String feature, {
  required List<String> roles,
  Map<dynamic, dynamic>? permissions,
  String action = 'edit',
}) {
  final moduleKey = _toModuleKey(feature);
  return hasModulePermission(
    moduleKey,
    action,
    roles: roles,
    permissions: permissions,
  );
}

/// Returns true if the user's plan includes [feature] (see [planAllows]).
bool planMeetsRequirement(String feature, String plan, {bool payrollKept = false}) =>
    planAllows(feature, plan, payrollKept: payrollKept);

/// The lowest plan that includes [feature], e.g. "PRO".
String requiredPlanFor(String feature) {
  for (final p in planLadder) {
    if (planAllows(feature, p)) return p;
  }
  return 'ENTERPRISE';
}

/// Alias for [requiredPlanFor] — used by desktop shell.
String requiredPlan(String feature) => requiredPlanFor(feature);
