import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, SupabaseClient;

/// Staff advances on the phone.
///
/// Money handed to an employee ahead of pay. Every figure here is the
/// server's: the views `staff_advance_balances`, `staff_advance_status` and
/// `staff_advance_history`, and what `payroll-run` plans for a run. Writes go
/// only through the database functions (give / update / cancel / settle),
/// never queued: an advance moves money now, so it needs a connection.
///
/// Not every database has advances (production does not yet). The phone asks
/// once -- a cheap read of `staff_advance_balances` -- and when the database
/// says it has no such thing, the app behaves exactly as before: no advance
/// screens, no `p_options`, nothing on screen about it.

double _n(dynamic v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
String? _s(dynamic v) => v == null ? null : '$v';

// ── Feature detection ──────────────────────────────────────────────────────

Future<bool>? _detected;

/// Does this database have staff advances?
///
/// A definite answer is kept for the session: the read worked (yes), or the
/// database answered that it has no such view (no). A transport failure --
/// no signal at start-up -- answers "no" for now but is NOT kept, so the next
/// ask tries again.
Future<bool> detectAdvances(SupabaseClient client, {bool force = false}) {
  if (_detected != null && !force) return _detected!;
  final ask = () async {
    try {
      await client
          .from('staff_advance_balances')
          .select('employee_id')
          .limit(1);
      return (answer: true, keep: true);
    } on PostgrestException catch (e) {
      debugPrint('[advances] not on this database: ${e.message}');
      // A gateway error is not the database's answer.
      return (answer: false, keep: !isGatewayCode(e.code));
    } catch (e) {
      debugPrint('[advances] could not ask (kept for retry): $e');
      return (answer: false, keep: false);
    }
  }();
  final out = ask.then((r) {
    if (!r.keep) _detected = null;
    return r.answer;
  });
  _detected = out;
  return out;
}

@visibleForTesting
void resetAdvancesDetection() => _detected = null;

/// An HTTP status (502, 504...) in the code slot means the reply came from a
/// gateway, not from Postgres refusing.
bool isGatewayCode(String? code) =>
    code == null || code.isEmpty || RegExp(r'^\d{3}$').hasMatch(code);

// ── What a failed write means ─────────────────────────────────────────────

/// A failed advance write, sorted for the screen.
///
/// `refused`: the database answered with a reason (a raised exception rolls
/// the whole call back), so nothing was saved -- say the reason.
/// Otherwise the reply was lost: the write may have gone through. Never say
/// "not saved"; offer a re-check. The same id goes with a retry, so it
/// cannot save twice.
({bool refused, String reason}) advanceWriteOutcome(Object e) {
  if (e is PostgrestException && !isGatewayCode(e.code)) {
    return (refused: true, reason: e.message);
  }
  if (e is PostgrestException) {
    return (
      refused: false,
      reason: 'The server answered ${e.code ?? ''} ${e.message}'.trim(),
    );
  }
  if (e is TimeoutException) {
    return (refused: false, reason: 'The server took too long to answer.');
  }
  return (refused: false, reason: '$e');
}

/// The server turned a pay run down because this app could not show an
/// advance that is due (process_payroll_run without advance_aware).
bool isAppUpdateRequired(Object e) =>
    '${e is PostgrestException ? '${e.message} ${e.details ?? ''}' : e}'
        .contains('APP_UPDATE_REQUIRED');

/// process_payroll_run's p_options on a database WITH advances. netPay goes
/// as earned; the server works out and takes the recovery.
Map<String, dynamic> advanceOptions({
  Iterable<String> skip = const [],
  Iterable<String> recoverAll = const [],
}) => {
  'advance_aware': true,
  'skip_advance': skip.toSet().toList(),
  'recover_all': recoverAll.toSet().toList(),
};

// ── Rows ───────────────────────────────────────────────────────────────────

/// One employee's row of `staff_advance_balances`.
class AdvanceBalance {
  final String employeeId;
  final int openAdvances;
  final double given;
  final double recovered;
  final double collected;
  final double writtenOff;
  final double outstanding;

  /// What the next run would take, before net pay caps it.
  final double duePerRun;
  final String? oldestOpenOn;

  const AdvanceBalance({
    required this.employeeId,
    this.openAdvances = 0,
    this.given = 0,
    this.recovered = 0,
    this.collected = 0,
    this.writtenOff = 0,
    this.outstanding = 0,
    this.duePerRun = 0,
    this.oldestOpenOn,
  });

  factory AdvanceBalance.fromJson(Map<String, dynamic> j) => AdvanceBalance(
    employeeId: '${j['employee_id']}',
    openAdvances: _n(j['open_advances']).round(),
    given: _n(j['given']),
    recovered: _n(j['recovered']),
    collected: _n(j['collected']),
    writtenOff: _n(j['written_off']),
    outstanding: _n(j['outstanding']),
    duePerRun: _n(j['due_per_run']),
    oldestOpenOn: _s(j['oldest_open_on']),
  );

  bool get owes => outstanding > 0;

  /// Something was given and it has all been dealt with by collecting or
  /// writing it off.
  bool get settled => outstanding <= 0 && (collected > 0 || writtenOff > 0);
}

/// One advance: a row of `staff_advance_status`.
class StaffAdvance {
  final String id;
  final String employeeId;
  final String givenOn;
  final String? createdAt;
  final double amount;
  final double recoveryPerRun;
  final String? accountId;
  final String? method;
  final String? note;
  final double recovered;
  final double collected;
  final double writtenOff;
  final double outstanding;
  final double takenBack;

  /// OPEN, SETTLED or CLEARED.
  final String status;

  /// Runs left at this advance's own per-run amount; null when nothing is
  /// taken automatically. A minimum: a short pay takes less.
  final int? runsToClear;

  /// Amount, account and date may still change.
  final bool editable;
  final bool cancellable;

  const StaffAdvance({
    required this.id,
    required this.employeeId,
    required this.givenOn,
    this.createdAt,
    required this.amount,
    this.recoveryPerRun = 0,
    this.accountId,
    this.method,
    this.note,
    this.recovered = 0,
    this.collected = 0,
    this.writtenOff = 0,
    this.outstanding = 0,
    this.takenBack = 0,
    this.status = 'OPEN',
    this.runsToClear,
    this.editable = false,
    this.cancellable = false,
  });

  factory StaffAdvance.fromJson(Map<String, dynamic> j) => StaffAdvance(
    id: '${j['advance_id']}',
    employeeId: '${j['employee_id']}',
    givenOn: '${j['given_on'] ?? ''}',
    createdAt: _s(j['created_at']),
    amount: _n(j['amount']),
    recoveryPerRun: _n(j['recovery_per_run']),
    accountId: _s(j['account_id']),
    method: _s(j['method']),
    note: _s(j['note']),
    recovered: _n(j['recovered']),
    collected: _n(j['collected']),
    writtenOff: _n(j['written_off']),
    outstanding: _n(j['outstanding']),
    takenBack: _n(j['taken_back']),
    status: '${j['status'] ?? 'OPEN'}'.toUpperCase(),
    runsToClear: j['runs_to_clear'] == null
        ? null
        : _n(j['runs_to_clear']).round(),
    editable: j['editable'] == true,
    cancellable: j['cancellable'] == true,
  );

  bool get isOpen => outstanding > 0;

  /// The note, or a plain name for an advance without one.
  String get title => (note ?? '').trim().isEmpty ? 'Advance' : note!.trim();
}

/// One event on an advance: a row of `staff_advance_history`.
class AdvanceEvent {
  final String id;
  final String advanceId;
  final String employeeId;

  /// GIVEN, RECOVERY, COLLECTION, WRITE_OFF or CANCELLED.
  final String event;
  final double amount;
  final String onDate;
  final String? recordedAt;
  final String? accountId;
  final String? payrollId;
  final String? runPeriod;
  final String? runFrom;
  final String? runTo;
  final String? note;
  final String? advanceGivenOn;

  const AdvanceEvent({
    required this.id,
    required this.advanceId,
    required this.employeeId,
    required this.event,
    required this.amount,
    required this.onDate,
    this.recordedAt,
    this.accountId,
    this.payrollId,
    this.runPeriod,
    this.runFrom,
    this.runTo,
    this.note,
    this.advanceGivenOn,
  });

  factory AdvanceEvent.fromJson(Map<String, dynamic> j) => AdvanceEvent(
    id: '${j['event_id']}',
    advanceId: '${j['advance_id']}',
    employeeId: '${j['employee_id']}',
    event: '${j['event'] ?? ''}'.toUpperCase(),
    amount: _n(j['amount']),
    onDate: '${j['on_date'] ?? ''}',
    recordedAt: _s(j['recorded_at']),
    accountId: _s(j['account_id']),
    payrollId: _s(j['payroll_id']),
    runPeriod: _s(j['run_period']),
    runFrom: _s(j['run_from']),
    runTo: _s(j['run_to']),
    note: _s(j['note']),
    advanceGivenOn: _s(j['advance_given_on']),
  );
}

/// Newest first, the way the History list reads.
List<AdvanceEvent> newestFirst(Iterable<AdvanceEvent> events) {
  final out = [...events];
  int cmp(AdvanceEvent a, AdvanceEvent b) {
    final d = b.onDate.compareTo(a.onDate);
    if (d != 0) return d;
    final r = (b.recordedAt ?? '').compareTo(a.recordedAt ?? '');
    if (r != 0) return r;
    return b.id.compareTo(a.id);
  }

  out.sort(cmp);
  return out;
}

/// One person's advances, as the Advances screen shows them.
class EmployeeAdvances {
  final AdvanceBalance? balance;

  /// Every advance not cancelled, oldest first (the order runs take from).
  final List<StaffAdvance> advances;

  /// Every event, newest first.
  final List<AdvanceEvent> history;

  const EmployeeAdvances({
    this.balance,
    this.advances = const [],
    this.history = const [],
  });

  List<StaffAdvance> get open => advances.where((a) => a.isOpen).toList();

  StaffAdvance? byId(String id) {
    for (final a in advances) {
      if (a.id == id) return a;
    }
    return null;
  }

  List<AdvanceEvent> eventsOf(String advanceId) =>
      history.where((e) => e.advanceId == advanceId).toList();
}

// ── Reads ──────────────────────────────────────────────────────────────────

Future<Map<String, AdvanceBalance>> fetchAdvanceBalances(
  SupabaseClient client,
  String tenantId,
) async {
  final rows = await client
      .from('staff_advance_balances')
      .select()
      .eq('tenant_id', tenantId)
      .limit(5000);
  return {
    for (final r in (rows as List))
      '${(r as Map)['employee_id']}': AdvanceBalance.fromJson(
        Map<String, dynamic>.from(r),
      ),
  };
}

Future<EmployeeAdvances> fetchEmployeeAdvances(
  SupabaseClient client,
  String tenantId,
  String employeeId,
) async {
  final res = await Future.wait([
    client
        .from('staff_advance_balances')
        .select()
        .eq('tenant_id', tenantId)
        .eq('employee_id', employeeId)
        .maybeSingle(),
    client
        .from('staff_advance_status')
        .select()
        .eq('tenant_id', tenantId)
        .eq('employee_id', employeeId)
        .order('given_on', ascending: true)
        .order('created_at', ascending: true)
        .order('advance_id', ascending: true),
    client
        .from('staff_advance_history')
        .select()
        .eq('tenant_id', tenantId)
        .eq('employee_id', employeeId)
        .limit(1000),
  ]);
  final bal = res[0] as Map?;
  return EmployeeAdvances(
    balance: bal == null
        ? null
        : AdvanceBalance.fromJson(Map<String, dynamic>.from(bal)),
    advances: [
      for (final r in (res[1] as List))
        StaffAdvance.fromJson(Map<String, dynamic>.from(r as Map)),
    ],
    history: newestFirst([
      for (final r in (res[2] as List))
        AdvanceEvent.fromJson(Map<String, dynamic>.from(r as Map)),
    ]),
  );
}

/// What one saved pay run took back from one person, per advance.
Future<List<AdvanceEvent>> fetchRunRecoveries(
  SupabaseClient client, {
  required String tenantId,
  required String payrollId,
  required String employeeId,
}) async {
  final rows = await client
      .from('staff_advance_history')
      .select()
      .eq('tenant_id', tenantId)
      .eq('payroll_id', payrollId)
      .eq('employee_id', employeeId)
      .eq('event', 'RECOVERY');
  final out = [
    for (final r in (rows as List))
      AdvanceEvent.fromJson(Map<String, dynamic>.from(r as Map)),
  ];
  out.sort(
    (a, b) => (a.advanceGivenOn ?? '').compareTo(b.advanceGivenOn ?? ''),
  );
  return out;
}

// ── Writes (database functions only) ───────────────────────────────────────

Future<Map<String, dynamic>> _rpc(
  SupabaseClient client,
  String fn,
  Map<String, dynamic> params,
) async {
  final data = await client
      .rpc(fn, params: params)
      .timeout(const Duration(seconds: 25));
  return data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
}

/// give_staff_advance. [id] is made once per sheet and sent again on a retry,
/// so a lost reply cannot give the money twice.
Future<Map<String, dynamic>> giveAdvance(
  SupabaseClient client, {
  required String tenantId,
  required String id,
  required String employeeId,
  required num amount,
  required String accountId,
  required String givenOn,
  required num recoveryPerRun,
  String? note,
}) => _rpc(client, 'give_staff_advance', {
  'p_tenant_id': tenantId,
  'p_id': id,
  'p_employee_id': employeeId,
  'p_amount': amount,
  'p_account_id': accountId,
  'p_given_on': givenOn,
  'p_recovery_per_run': recoveryPerRun,
  'p_note': (note ?? '').trim().isEmpty ? null : note!.trim(),
});

Future<Map<String, dynamic>> updateAdvance(
  SupabaseClient client, {
  required String tenantId,
  required StaffAdvance advance,
  required num recoveryPerRun,
  String? note,
  num? amount,
  String? accountId,
  String? givenOn,
}) => _rpc(client, 'update_staff_advance', {
  'p_tenant_id': tenantId,
  'p_id': advance.id,
  'p_amount': amount ?? advance.amount,
  'p_account_id': accountId ?? advance.accountId,
  'p_given_on': givenOn ?? advance.givenOn,
  'p_recovery_per_run': recoveryPerRun,
  'p_note': (note ?? '').trim().isEmpty ? null : note!.trim(),
});

Future<Map<String, dynamic>> cancelAdvance(
  SupabaseClient client, {
  required String tenantId,
  required String id,
}) =>
    _rpc(client, 'cancel_staff_advance', {'p_tenant_id': tenantId, 'p_id': id});

/// settle_staff_advance: [mode] COLLECT (money back into [accountId]) or
/// WRITE_OFF (an expense, no money moves). [opId] is reused on a retry.
Future<Map<String, dynamic>> settleAdvance(
  SupabaseClient client, {
  required String tenantId,
  required String opId,
  required String employeeId,
  required String mode,
  required num amount,
  String? accountId,
  required String on,
}) => _rpc(client, 'settle_staff_advance', {
  'p_tenant_id': tenantId,
  'p_op_id': opId,
  'p_employee_id': employeeId,
  'p_mode': mode,
  'p_amount': amount,
  'p_account_id': mode == 'COLLECT' ? accountId : null,
  'p_on': on,
});

// ── Wording ────────────────────────────────────────────────────────────────

const _mon = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// '2026-11-18' → '18 Nov'; with [year], '18 Nov 2026'.
String shortDay(String iso, {bool year = false}) {
  final d = DateTime.tryParse(iso);
  if (d == null) return iso;
  return '${d.day} ${_mon[d.month - 1]}${year ? ' ${d.year}' : ''}';
}

/// A recorded time in the shop's local time: '18 Nov, 6:15 pm'.
String shortStamp(String? iso) {
  final d = DateTime.tryParse(iso ?? '')?.toLocal();
  if (d == null) return '';
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final m = d.minute.toString().padLeft(2, '0');
  return '${d.day} ${_mon[d.month - 1]}, $h:$m ${d.hour < 12 ? 'am' : 'pm'}';
}

/// 'At least 3 pay runs' style count for an amount at a per-run take. A
/// count of runs, not money: how many times [perRun] goes into [amount],
/// rounded up. Null when nothing is taken automatically.
int? runsNeeded(num amount, num perRun) {
  if (perRun <= 0 || amount <= 0) return null;
  return (amount / perRun).ceil();
}

/// The words for one event in an advance's history.
String eventTitle(AdvanceEvent e, {String? advanceTitle}) => switch (e.event) {
  'GIVEN' =>
    advanceTitle == null ? 'Advance given' : 'Advance given · $advanceTitle',
  'RECOVERY' => 'Taken back in ${runName(e)}',
  'COLLECTION' => 'Paid back',
  'WRITE_OFF' => 'Written off',
  'CANCELLED' =>
    advanceTitle == null ? 'Advance cancelled' : 'Cancelled · $advanceTitle',
  _ => e.event,
};

const _months = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

/// 'November run' for a month, '16 – 22 Nov run' for any other window.
String runName(AdvanceEvent e) {
  final p = e.runPeriod ?? '';
  final m = RegExp(r'^(\d{4})-(\d{2})$').firstMatch(p);
  if (m != null) {
    final mo = int.parse(m.group(2)!);
    if (mo >= 1 && mo <= 12) return '${_months[mo - 1]} run';
  }
  if (e.runFrom != null && e.runTo != null) {
    final a = DateTime.tryParse(e.runFrom!), b = DateTime.tryParse(e.runTo!);
    if (a != null && b != null) {
      if (a == b) return '${shortDay(e.runFrom!)} run';
      return a.month == b.month
          ? '${a.day} – ${b.day} ${_mon[b.month - 1]} run'
          : '${shortDay(e.runFrom!)} – ${shortDay(e.runTo!)} run';
    }
  }
  return 'a pay run';
}
