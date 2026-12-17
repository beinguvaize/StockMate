// "Plan ended" lock on the phone (server: migration 20270210).
//
// The lock is the SERVER's answer: get_plan_usage().locked, worked out from
// the shop's plan state and the owner's switch. The phone never works it out
// from dates. While the switch is off (or the shop is exempt or paid up) it
// is false and nothing on screen changes.
//
// What is locked: new and changed entries (bills, invoices, estimates,
// purchases, expenses, products, stock, clients, suppliers, payroll, orders,
// van routes, logins). What stays open: every view, print, share, PDF,
// export, reports, collecting payments, sign-in, support. The offline queue
// is not touched: bills already queued are sent as before and the server
// accepts and flags them.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/plan/plans.dart';
import 'package:mobile_app/core/supabase/client.dart';

/// What the lock needs from a get_plan_usage answer.
class PlanLock {
  final bool locked;
  final String? planState;
  final DateTime? endedOn;

  /// The plan offered on renew (GROWTH / PRO / ENTERPRISE).
  final String lastPlan;

  const PlanLock({required this.locked, this.planState, this.endedOn, this.lastPlan = 'GROWTH'});

  /// Not locked: what every screen sees while the switch is off, before the
  /// first read, offline, or when the read fails (the server still decides).
  static const open = PlanLock(locked: false);

  factory PlanLock.fromUsage(Object? usage) {
    if (usage is! Map) return open;
    final ended = usage['plan_ended_on'];
    return PlanLock(
      locked: usage['locked'] == true,
      planState: usage['plan_state'] as String?,
      endedOn: ended is String ? DateTime.tryParse(ended) : null,
      lastPlan: normalisePlan(usage['last_plan'] as String?),
    );
  }
}

// ── the poster's words (same as the web: src/lib/planLock.js) ─────────────

final _inr = NumberFormat.decimalPattern('en_IN');
String _rupees(num n) => '₹${_inr.format(n.round())}';

/// The poster's plan block, from the plan source (plans.dart).
class PlanOffer {
  final String plan;
  final String label;
  final String summary;
  final String price;
  final String? perDay;
  const PlanOffer(this.plan, this.label, this.summary, this.price, this.perDay);
}

PlanOffer planOffer(String? plan) {
  final p = planInfo(plan);
  final users = p.maxUsers == -1
      ? 'Unlimited users'
      : p.maxUsers == 1
      ? '1 user'
      : '${p.maxUsers} users';
  final bills = p.maxInvoices == -1 ? 'unlimited bills' : '${_inr.format(p.maxInvoices)} bills a month';
  return PlanOffer(
    p.key,
    p.label,
    '$users · $bills',
    _rupees(p.yearlyRupees),
    p.yearlyRupees > 0 ? 'About ${_rupees(p.yearlyRupees / 365)} a day' : null,
  );
}

/// '14 Dec' in India time; empty when unknown.
String endedOnText(DateTime? d) {
  if (d == null) return '';
  final ist = d.toUtc().add(const Duration(hours: 5, minutes: 30));
  // No DateFormat: it needs locale data loaded first; English month names only.
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${ist.day} ${months[ist.month - 1]}';
}

/// The kicker: 'Your plan ended on 14 Dec' (or without a date).
String endedLine(DateTime? d) {
  final day = endedOnText(d);
  return day.isEmpty ? 'Your plan has ended' : 'Your plan ended on $day';
}

class PosterBenefit {
  final String key;
  final String title;
  final String sub;
  const PosterBenefit(this.key, this.title, this.sub);
}

/// "Renewing gives you back" for the plan on offer. Every line must be true
/// of that plan: the bill line comes from the plan's monthly cap; backups run
/// weekly and are kept 90 days, so no "daily" claim.
List<PosterBenefit> posterBenefits(String? plan) {
  final cap = planInfo(plan).maxInvoices;
  return [
    PosterBenefit(
      'bills',
      cap == -1 ? 'Unlimited GST bills' : '${_inr.format(cap)} GST bills a month',
      'Sales and invoices',
    ),
    const PosterBenefit('stock', 'Stock & purchases', 'Every item tracked'),
    const PosterBenefit('dues', 'Customer dues', 'Collect and remind'),
    const PosterBenefit('gst', 'GST reports', 'GSTR-1 and GSTR-3B'),
    const PosterBenefit('devices', 'Phone, PC and till', 'Till works offline'),
    const PosterBenefit('backup', 'Backed up for you', 'Weekly, kept 90 days'),
  ];
}

// ── reading the lock ───────────────────────────────────────────────────────

typedef PlanUsageReader = Future<Object?> Function();

/// One small RPC. Tests override this provider.
final planUsageReaderProvider = Provider<PlanUsageReader>(
  (ref) =>
      () => supabase.rpc('get_plan_usage').timeout(const Duration(seconds: 10)),
);

/// The shop's lock: read once per signed-in shop, again on resume and after
/// a PLAN-03 refusal (ref.invalidate). A failed read (offline) is "open".
/// The server refuses only a live bill sent while the cashier waits
/// (x-bill-online) and adding a login; every other write is accepted and
/// flagged for the owner. So the gate on the screen is what stops an entry;
/// a refusal, when one arrives, opens the poster.
final planLockProvider = FutureProvider<PlanLock>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return PlanLock.open;
  try {
    return PlanLock.fromUsage(await ref.read(planUsageReaderProvider)());
  } catch (e) {
    // Not a write: nothing to surface; logged so it is not silent.
    // ignore: avoid_print
    print('[planLock] get_plan_usage failed, treating as open: $e');
    return PlanLock.open;
  }
});

/// The lock now, without waiting: open until the first read lands.
PlanLock currentPlanLock(WidgetRef ref) => ref.read(planLockProvider).valueOrNull ?? PlanLock.open;

// ── a PLAN-03 refusal that still arrives ──────────────────────────────────

/// Does this text carry the server's plan-ended refusal?
bool isPlanEndedText(String? raw) => raw != null && (raw.contains('PLAN_ENDED') || raw.contains('PLAN-03'));

final StreamController<void> _ended = StreamController<void>.broadcast();

/// Fired when a write is refused PLAN-03 (state read before the plan ended):
/// the app re-reads the lock and shows the renew poster.
Stream<void> get planEndedEvents => _ended.stream;

/// Tell the app a PLAN-03 refusal arrived. Returns whether it was one.
bool announcePlanEnded(String? code, [String? raw]) {
  if (code != 'PLAN-03' && !isPlanEndedText(raw)) return false;
  _ended.add(null);
  return true;
}
