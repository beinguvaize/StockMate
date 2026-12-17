// The paid plans as the phone shows them: name, yearly price and limits.
//
// The ONE source on the web is src/lib/tenancy.js (PLANS); the server's
// limits are plan_limits() (migration 20270207). This file copies only what
// the phone shows, and test/plans_parity_test.dart reads tenancy.js and fails
// if a label, price or limit here differs from it. Change tenancy.js first.

class PlanInfo {
  final String key;
  final String label;

  /// Rupees a year, the price paid (no GST line).
  final int yearlyRupees;

  /// -1 = unlimited.
  final int maxUsers;

  /// Monthly bill cap; -1 = unlimited.
  final int maxInvoices;

  const PlanInfo({
    required this.key,
    required this.label,
    required this.yearlyRupees,
    required this.maxUsers,
    required this.maxInvoices,
  });
}

const Map<String, PlanInfo> kPaidPlans = {
  'GROWTH': PlanInfo(key: 'GROWTH', label: 'Growth', yearlyRupees: 1999, maxUsers: 1, maxInvoices: 300),
  'PRO': PlanInfo(key: 'PRO', label: 'Pro', yearlyRupees: 2999, maxUsers: 3, maxInvoices: -1),
  'ENTERPRISE': PlanInfo(key: 'ENTERPRISE', label: 'Enterprise', yearlyRupees: 7999, maxUsers: -1, maxInvoices: -1),
};

/// GROWTH / PRO / ENTERPRISE; STARTER and anything unknown are GROWTH (the
/// plan a renew is offered on, as the web's normalisePlan).
String normalisePlan(String? plan) {
  final k = (plan ?? '').trim().toUpperCase();
  if (k == 'STARTER') return 'GROWTH';
  return kPaidPlans.containsKey(k) ? k : 'GROWTH';
}

PlanInfo planInfo(String? plan) => kPaidPlans[normalisePlan(plan)]!;
