import 'package:mobile_app/core/database/sync_errors.dart'
    show classifyFailure, FailureKind;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show FunctionException, PostgrestException;

/// Pay runs on the phone.
///
/// The phone does not work out anyone's pay. It asks the `payroll-run` server
/// function, which runs the same rules the web page uses, and saves through
/// `process_payroll_run` in the database, which writes the run and its salary
/// expenses together. Nothing here adds, subtracts or rounds money.

double _n(dynamic v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;

/// One person's line in a run, as the server worked it out.
class PayLine {
  /// The server's own line, sent back untouched when the run is saved so the
  /// record matches what the web would have stored.
  final Map<String, dynamic> raw;
  const PayLine(this.raw);

  String get employeeId => '${raw['employeeId']}';
  String get name => (raw['employeeName'] ?? '') as String;
  String get payType => '${raw['payType'] ?? ''}'.toUpperCase();
  bool get isDayRate => payType == 'DAILY' || payType == 'HOURLY';
  bool get isWeekly => payType == 'WEEKLY';
  double get daysWorked => _n(raw['daysWorked']);
  double get dailyRate => _n(raw['dailyRate']);
  double get basePay => _n(raw['basePay']);
  double get lopDays => _n(raw['lopDays']);
  double get lopAmount => _n(raw['lopAmount']);
  int get periodDays => _n(raw['periodDays']).round();
  int get cycleDays => _n(raw['cycleDays']).round();
  double get alreadyPaid => _n(raw['alreadyPaid']);
  double get statutoryTotal => _n(raw['statutoryTotal']);
  double get bonus => _n(raw['bonus']);
  double get deductions => _n(raw['deductions']);
  double get netPay => _n(raw['netPay']);
  int get leaveDays => _n(raw['leaveDays']).round();
  int get sickDays => _n(raw['sickDays']).round();
  int get leaveUsed => _n(raw['leaveUsed']).round();
  int get leaveAllowed => _n(raw['leaveAllowed']).round();
  bool get leaveExceeded => raw['leaveExceeded'] == true;
}

class EarlierRun {
  final String period;
  final double totalNet;
  const EarlierRun(this.period, this.totalNet);
}

class PayRun {
  /// 'YYYY-MM' for a whole month, else 'from/to' — what the run is saved under.
  final String period;
  final String from;
  final String to;
  final List<PayLine> items;

  /// Staff on leave, left out unless switched in.
  final List<PayLine> held;
  final double totalBase;
  final double totalNet;
  final List<EarlierRun> earlierRuns;

  /// True when saving would pay somebody twice for days already paid.
  final bool mustConfirm;

  /// Every live run these figures took into account (20270224). Sent back
  /// with the save, so the server refuses only a run saved since. Null when
  /// the server's payroll-run is older and gives no list: nothing is sent and
  /// the server does not check.
  final List<String>? seenRunIds;

  const PayRun({
    required this.period,
    required this.from,
    required this.to,
    required this.items,
    required this.held,
    required this.totalBase,
    required this.totalNet,
    required this.earlierRuns,
    required this.mustConfirm,
    this.seenRunIds,
  });

  double get alreadyPaid => items.fold(0, (t, i) => t + i.alreadyPaid);

  PayLine? lineFor(String employeeId) {
    for (final l in [...items, ...held]) {
      if (l.employeeId == employeeId) return l;
    }
    return null;
  }

  factory PayRun.fromJson(Map<String, dynamic> j) {
    final run = Map<String, dynamic>.from(j['run'] as Map);
    List<PayLine> lines(dynamic v) => ((v as List?) ?? const [])
        .map((e) => PayLine(Map<String, dynamic>.from(e as Map)))
        .toList();
    return PayRun(
      period: '${j['period']}',
      from: '${run['from']}',
      to: '${run['to']}',
      items: lines(run['items']),
      held: lines(run['held']),
      totalBase: _n(run['totalBase']),
      totalNet: _n(run['totalNet']),
      earlierRuns: ((j['already_paid_runs'] as List?) ?? const [])
          .map((e) => EarlierRun('${(e as Map)['period']}', _n(e['total_net'])))
          .toList(),
      mustConfirm: j['must_confirm_already_paid'] == true,
      seenRunIds: j['seen_run_ids'] is List
          ? (j['seen_run_ids'] as List).map((e) => '$e').toList()
          : null,
    );
  }
}

String isoDay(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Said when the server did not answer (a gateway 502/503/504 while the
/// database stalls, no connection, a time limit). Same words as the web.
const kUnreachableText =
    "Couldn't reach the server. Nothing was changed. Try again.";

/// True when the server (or the gateway in front of it) did not give its own
/// answer. payroll-run's own 502 `read_failed` is that too: it could not read.
/// A refusal the database gave is false.
bool payrollUnreachable(Object e) {
  if (e is FunctionException) {
    final d = e.details;
    if (d is Map && d['reason'] == 'read_failed') return true;
    return const {408, 429, 502, 503, 504}.contains(e.status);
  }
  return classifyFailure(e) == FailureKind.transport;
}

/// process_payroll_run refused with 23505 on THIS run's payroll row:
/// constraint payroll_pkey with the key exactly the run id. Only then is the
/// run saved (by an earlier slide). A collision on an expense or advance-entry
/// key means this call's own insert rolled back: nothing was saved, so it is
/// a refusal and must never read as "Paid". Same for any other 23505.
bool isRunAlreadySaved(Object e, String runId) {
  if (e is! PostgrestException || e.code != '23505' || runId.isEmpty) return false;
  final text = '${e.message} ${e.details ?? ''}';
  return text.contains('"payroll_pkey"') && text.contains('Key (id)=($runId)');
}

/// The words when the slide could not be costed: this slide sent nothing.
/// When the slide before it may have saved (its reply was lost), that is still
/// said: costing failing now does not make the earlier slide "not saved".
/// Same rule as the web (src/lib/payrollCommit.js costFailureText).
String payCostFailureText(Object e, {bool maySavedBefore = false}) {
  if (!maySavedBefore) {
    return payrollProblem(e, 'Nothing was paid: the pay could not be worked out.');
  }
  final thisSlide = payrollUnreachable(e)
      ? 'This slide could not reach the server, so it sent nothing.'
      : 'This slide sent nothing: the pay could not be worked out (${payrollError(e)}).';
  return 'The last slide may already be saved: the server did not confirm it. '
      '$thisSlide Slide again: if it did go through, nobody is paid twice.';
}

/// What a failed read says: the plain sentence when the server did not
/// answer, the server's own reason otherwise.
String payrollProblem(Object e, String what) =>
    payrollUnreachable(e) ? kUnreachableText : '$what (${payrollError(e)})';

/// The real reason a call failed, never `Instance of ...`.
String payrollError(Object e) {
  if (e is FunctionException) {
    final d = e.details;
    if (d is Map && d['message'] != null) return '${d['message']}';
    return 'Server answered ${e.status}${d != null ? ': $d' : ''}';
  }
  if (e is PostgrestException) {
    return [
      e.message,
      if (e.details != null && '${e.details}'.isNotEmpty) '${e.details}',
      if (e.code != null && e.code!.isNotEmpty) '(${e.code})',
    ].join(' — ');
  }
  return '$e';
}

/// Ask the server what everyone is owed for [from]..[to].
Future<PayRun> fetchPayRun({
  required String tenantId,
  required String from,
  required String to,
  Iterable<String> includeOnLeave = const [],
  Map<String, Map<String, num>> adjustments = const {},
}) async {
  final res = await supabase.functions.invoke('payroll-run', body: {
    'tenant_id': tenantId,
    'from': from,
    'to': to,
    'include_on_leave': includeOnLeave.toList(),
    'adjustments': adjustments,
  });
  return PayRun.fromJson(Map<String, dynamic>.from(res.data as Map));
}

/// Save a run. The database writes the run and one salary expense per person
/// in a single step. Sending the same [runId] again returns the run already
/// saved, so a retry after a lost reply cannot pay twice.
Future<({int expenses, bool replayed})> savePayRun({
  required String tenantId,
  required String runId,
  required String period,
  required String paymentMethod,
  required List<PayLine> lines,
  // The runs the costing saw (PayRun.seenRunIds, 20270224). Null: not sent.
  List<String>? seenRunIds,
}) async {
  final Object? data;
  try {
    data = await supabase.rpc('process_payroll_run', params: {
      'p_tenant_id': tenantId,
      'p_run_id': runId,
      'p_period': period,
      'p_payment_method': paymentMethod,
      'p_items': lines.map((l) => l.raw).toList(),
      'p_processed_at': DateTime.now().toUtc().toIso8601String(),
      // The server refuses a run saved since these figures were worked out.
      if (seenRunIds != null) 'p_options': {'seen_run_ids': seenRunIds},
    });
  } on PostgrestException catch (e) {
    // The run id is already taken: an earlier slide of this same run
    // committed (its reply was lost, or it was still saving when this one
    // arrived). The run IS saved; never "may not have saved. duplicate key".
    if (isRunAlreadySaved(e, runId)) return (expenses: 0, replayed: true);
    rethrow;
  }
  final m = data is Map ? data : const {};
  return (
    expenses: _n(m['expenses']).round(),
    replayed: m['replayed'] == true
  );
}

/// process_payroll_run refused a repeat (20270224): a run saved after these
/// figures were worked out already paid these people for some of these
/// dates. Nothing was paid; the screen costs again and shows the new figures.
bool isRepeatRefused(Object e) => e is PostgrestException && e.code == 'PT409';

/// The server's own sentence and its hint, for a refused repeat.
String repeatRefusalText(Object e) => e is PostgrestException
    ? [e.message, if ((e.hint ?? '').isNotEmpty) e.hint].join(' ')
    : payrollError(e);

// ── Wording ────────────────────────────────────────────────────────────────

/// 22 → '22', 20.5 → '20½'.
String daysLabel(double days) {
  final whole = days.floor();
  final half = (days - whole) >= 0.5;
  if (half) return whole == 0 ? '½' : '$whole½';
  return '$whole';
}

/// The grey line under a name on the Run Payroll list, and the red part of it
/// (an absence cut) kept apart so it can be coloured.
({String text, String? cut}) payLineNote(PayLine l) {
  final parts = <String>[];
  String? cut;
  if (l.isDayRate) {
    final d = l.daysWorked;
    parts.add('${daysLabel(d)} ${d == 1 ? 'day' : 'days'} × ${Money.inr(l.dailyRate)}');
  } else {
    final wholeCycle = l.cycleDays > 0 && l.periodDays >= l.cycleDays;
    parts.add(wholeCycle
        ? (l.isWeekly ? 'Weekly salary' : 'Monthly salary')
        : '${l.periodDays} of ${l.cycleDays} days of salary');
    if (l.leaveAllowed > 0 && l.leaveUsed > 0) {
      parts.add('leave ${l.leaveUsed} of ${l.leaveAllowed}');
    }
    if (l.lopDays > 0) {
      cut = '${daysLabel(l.lopDays)} absent −${Money.inr(l.lopAmount)}';
    }
  }
  if (l.alreadyPaid > 0) parts.add('${Money.inr(l.alreadyPaid)} already paid');
  return (text: parts.join(' · '), cut: cut);
}

/// [d] moved by [n] calendar days.
///
/// Never `d.add(Duration(days: n))`: that adds 24-hour blocks, so across a
/// clock change it lands at 23:00 the day before and a month of days comes out
/// with one repeated and the last one missing.
DateTime addDays(DateTime d, int n) => DateTime(d.year, d.month, d.day + n);

/// How many calendar days from [a] to [b], counting both.
int daysInclusive(DateTime a, DateTime b) =>
    DateTime.utc(b.year, b.month, b.day)
        .difference(DateTime.utc(a.year, a.month, a.day))
        .inDays +
    1;

/// Monday of the week [d] falls in.
DateTime weekStart(DateTime d) {
  final day = DateTime(d.year, d.month, d.day);
  return addDays(day, 1 - day.weekday);
}

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const monthNames = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

/// '16 – 22 Nov 2026', '28 Nov – 4 Dec 2026', '23 Nov 2026'.
String rangeLabel(DateTime a, DateTime b, {bool year = true}) {
  final y = year ? ' ${b.year}' : '';
  if (a.year == b.year && a.month == b.month && a.day == b.day) {
    return '${a.day} ${_mon[a.month - 1]}$y';
  }
  if (a.year == b.year && a.month == b.month) {
    return '${a.day} – ${b.day} ${_mon[b.month - 1]}$y';
  }
  return '${a.day} ${_mon[a.month - 1]} – ${b.day} ${_mon[b.month - 1]}$y';
}

String dayLabel(DateTime d) => '${d.day} ${_mon[d.month - 1]} ${d.year}';
