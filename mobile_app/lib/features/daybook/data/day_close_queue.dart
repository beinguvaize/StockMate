// What of this phone's queue stands in the way of closing a day. The queue is
// only read here; it is sent by SyncService.
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart' show JobStatus, SyncService;
import 'package:mobile_app/core/utils/money.dart';

import 'day_book_rules.dart' show addUp;

/// Tables and calls that move no money of a day. Anything else that is owed
/// counts as money, also a kind added later.
const _noMoney = {'clients', 'suppliers', 'vehicles', 'products', 'product_batches', 'adjust_inventory_atomic'};

const _names = {
  'process_sale': ('bill', 'bills'), 'sales': ('bill change', 'bill changes'), 'void_sale': ('voided bill', 'voided bills'),
  'settle_client_payment': ('collection', 'collections'),
  'edit_client_payment': ('collection change', 'collection changes'),
  'delete_client_payment': ('collection change', 'collection changes'),
  'process_purchase': ('purchase', 'purchases'), 'settle_purchase_payment': ('supplier payment', 'supplier payments'),
  'expenses': ('expense', 'expenses'),
};

Map<String, dynamic> _payload(SyncMutation j) {
  try {
    return Map<String, dynamic>.from(jsonDecode(j.payload) as Map);
  } catch (_) {
    return const {};
  }
}

/// Money entries not delivered yet, in words ("1 bill, 2 collections"); null
/// when there are none. A change to a bill the server refused is left out: it
/// waits for the owner like the bill, and is in no figure.
///
/// With [carriedOver], only what a carried opening over those days would be
/// without: not a bill or a collection, which it counts from the queue, and
/// nothing dated on another day. An entry that says no date can be of any.
Future<String?> moneyOwed(AppDatabase db, String tenantId, {bool Function(String date)? carriedOver}) async {
  final jobs = await (db.select(db.syncMutations)
        ..where((t) => t.status.isIn([...JobStatus.owed, JobStatus.failed]))
        ..orderBy([(t) => OrderingTerm(expression: t.id)]))
      .get();
  final refused = {
    for (final j in jobs)
      if (j.status == JobStatus.failed && j.rpcName == 'process_sale') '${_payload(j)['p_id']}',
  };
  final count = <(String, String), int>{};
  for (final j in jobs) {
    final kind = j.rpcName ?? j.targetTable;
    if (j.status == JobStatus.failed || _noMoney.contains(kind)) continue;
    final p = _payload(j);
    final shop = p['p_tenant_id'] ?? p['tenant_id'];
    if (shop != null && shop != tenantId) continue;
    if (kind == 'sales' && refused.contains('${p['id']}')) continue;
    if (kind == 'void_sale' && refused.contains('${p['p_id']}')) continue;
    if (carriedOver != null) {
      if (const {'process_sale', 'settle_client_payment'}.contains(kind)) continue;
      final date = _dateOf(p);
      if (date.isNotEmpty && !carriedOver(date)) continue;
    }
    final name = _names[kind] ?? ('entry', 'entries');
    count[name] = (count[name] ?? 0) + 1;
  }
  if (count.isEmpty) return null;
  return [for (final MapEntry(:key, :value) in count.entries) '$value ${value == 1 ? key.$1 : key.$2}'].join(', ');
}

/// Whether this phone holds bills back (Send my bills: end of day, or a timer). A
/// change to one waits with it, and only Send now lets them go: an ordinary sync
/// does not.
Future<bool> billsHeldBack(AppDatabase db) async => (await (db.select(db.syncMutations)
          ..where((t) => t.targetTable.equals(SyncService.kWaitingSaleTable) & t.status.isIn(JobStatus.owed))
          ..limit(1))
        .get())
    .isNotEmpty;

/// The day of an entry, '' when it says none.
String _dateOf(Map<String, dynamic> p) => '${p['p_date'] ?? p['date'] ?? ''}'.split('T').first;

/// The field that says what a refused entry was worth, by kind.
const _amountOf = {
  'process_sale': 'p_total_amount', 'settle_client_payment': 'p_amount',
  'process_purchase': 'p_total_amount', 'settle_purchase_payment': 'p_amount', 'expenses': 'amount',
};

/// The cash a refused entry put in the drawer, below 0 when it went out. Of a
/// bill it is what was taken as process_sale records it (offlineSaleTakings): on
/// a cash bill, and on a credit bill of a client. On a credit bill of no client
/// the server posts no cash, sent or not, so it is 0 there; and for UPI.
double _cashMoved(String kind, Map<String, dynamic> p) {
  double n(String key) => (p[key] as num?)?.toDouble() ?? 0;
  String upper(String key) => '${p[key] ?? 'CASH'}'.toUpperCase();
  switch (kind) {
    case 'settle_client_payment':
      return upper('p_method') == 'CASH' ? n('p_amount') : 0;
    case 'process_purchase':
      // As the server posts it: on a credit purchase, the part paid now.
      final credit = upper('p_payment_type') == 'CREDIT';
      if (!credit && upper('p_payment_type') != 'CASH') return 0;
      final total = n('p_total_amount');
      final paid = p['p_paid_amount'] == null ? (credit ? 0.0 : total) : n('p_paid_amount');
      return -paid.clamp(0, total).toDouble();
    case 'settle_purchase_payment':
      return upper('p_method') == 'CASH' ? -n('p_amount') : 0;
    case 'expenses':
      return upper('payment_method') == 'CASH' ? -n('amount') : 0;
  }
  final method = upper('p_payment_method');
  final client = p['p_shop_id'] != null && !const ['', 'WALKIN'].contains(upper('p_shop_id'));
  if (method != 'CASH' && !(method == 'CREDIT' && client)) return 0;
  final total = n('p_total_amount');
  final paid = p['p_paid_amount'] == null ? (p['p_payment_status'] == 'PAID' ? total : 0) : n('p_paid_amount');
  return paid <= 0 ? 0 : (paid > total ? total : paid.toDouble());
}

typedef _Refused = ({String kind, String date, double amount, double cash});

/// The entries the server refused on the days [on] picks, oldest first.
Future<List<_Refused>> _refused(AppDatabase db, String tenantId, bool Function(String date) on) async {
  final jobs = await (db.select(db.syncMutations)
        ..where((t) => t.status.equals(JobStatus.failed))
        ..orderBy([(t) => OrderingTerm(expression: t.id)]))
      .get();
  final found = <_Refused>[];
  for (final j in jobs) {
    final kind = j.rpcName ?? j.targetTable;
    final field = _amountOf[kind];
    if (field == null) continue;
    final p = _payload(j);
    final shop = p['p_tenant_id'] ?? p['tenant_id'];
    if (shop != null && shop != tenantId) continue;
    final date = _dateOf(p);
    if (!on(date)) continue;
    found.add((kind: kind, date: date, amount: (p[field] as num?)?.toDouble() ?? 0, cash: _cashMoved(kind, p)));
  }
  return found;
}

/// "1 bill of ₹500": each kind with its count and total, [when] after it.
List<String> _named(List<_Refused> entries, {String when = ''}) => [
      for (final kind in _amountOf.keys)
        if ([for (final e in entries) if (e.kind == kind) e.amount] case final List<double> a when a.isNotEmpty)
          '${a.length} ${a.length == 1 ? _names[kind]!.$1 : _names[kind]!.$2} of ${Money.inr(addUp(a))}${a.length == 1 ? '' : ' in all'}$when',
    ];

String _list(List<String> parts) =>
    parts.length == 1 ? parts.single : '${parts.take(parts.length - 1).join(', ')} and ${parts.last}';

/// How the cash of [moved] is left out of a count; null when none moved.
String? _leaveOut(List<double> moved) {
  final taken = addUp(moved.where((v) => v > 0)), paid = -addUp(moved.where((v) => v < 0));
  String money(double v) => v == v.roundToDouble() ? Money.inr(v) : Money.inrExact(v);
  if (taken == 0 && paid == 0) return null;
  return [
    if (taken > 0) 'do not count the ${money(taken)} taken in cash',
    if (paid > 0) 'count the ${money(paid)} paid in cash as if it were still there',
  ].join(' and ');
}

/// The dialog's line on entries of [date] the server refused, each kind by
/// name with its count and total; null when there are none.
///
/// With cash in them it says what to do. Retry sends an entry with its own
/// date, so it is for before the close. After it, the entry is entered again on
/// the next day: its cash then must not be in this day's count (or, paid out,
/// must be), or the difference and the entry both bring it.
Future<String?> refusedLine(AppDatabase db, String tenantId, String date) async {
  final entries = await _refused(db, tenantId, (d) => d == date);
  if (entries.isEmpty) return null;
  final one = entries.length == 1;
  final (it, its) = one ? ('it', 'its') : ('them', 'their');
  final start = 'The server refused ${_list(_named(entries))}. ${one ? 'It is' : 'They are'} not in these figures';
  final moved = [for (final e in entries) e.cash];
  final count = _leaveOut(moved);
  if (count == null) return '$start.';
  final into = moved.any((v) => v > 0), out = moved.any((v) => v < 0);
  final cash = into && out ? 'have moved' : into ? 'be in the drawer' : 'have left the drawer';
  return '$start, but $its cash may $cash. Retry or discard $it before you close. '
      'If you close now, $count; the next day, discard $it and enter $it again.';
}

/// Whether the server refused an entry dated before [date].
Future<bool> refusedBefore(AppDatabase db, String tenantId, String date) async =>
    (await _refused(db, tenantId, (d) => d.isNotEmpty && d.compareTo(date) < 0)).isNotEmpty;

/// The line on refused entries of the days [on] picks: days before the one
/// being closed that nobody closed, each entry with its date; null for none.
///
/// The way out is not that of the day itself. Sent again, such an entry goes to
/// its own day, and the [opening] of the day being closed does not follow. So it
/// turns on whether that opening has its cash: not when it is the figure
/// [carried] into the day, which cannot have it; it has when it is that figure
/// and the entries' cash. Any other opening was typed, and only the person knows.
///
/// An opening that has it: the server takes the entry sent later for cash that came
/// after that opening (20270316) and adds it once more, until the opening is saved
/// again. After the close that cannot be done, so it is for before. On an older
/// server saving it again changes nothing.
Future<String?> refusedEarlierLine(AppDatabase db, String tenantId, bool Function(String date) on,
    {required double opening, required Future<double?> Function() carried}) async {
  final entries = await _refused(db, tenantId, on);
  if (entries.isEmpty) return null;
  final days = {for (final e in entries) e.date}.toList()..sort();
  final list = _list([
    for (final d in days)
      ..._named([for (final e in entries) if (e.date == d) e],
          when: ' (${DateFormat('d MMM').format(DateTime.parse(d))})'),
  ]);
  final start = 'The server refused $list, of ${days.length == 1 ? 'a day' : 'days'} nobody closed.';
  final one = entries.length == 1;
  final (it, its) = one ? ('it', 'its') : ('them', 'their');
  final count = _leaveOut([for (final e in entries) e.cash]);
  if (count == null) return start;
  final without = await carried();
  if (without == opening) {
    return "$start ${one ? 'Its' : 'Their'} cash is not in this day's opening. Discard $it and enter $it again today; "
        'do not retry $it. If you close now, $count; the next day, discard $it and enter $it again.';
  }
  if (without != null && addUp([without, for (final e in entries) e.cash]) == opening) {
    return "$start This day's opening has $its cash already: retry $it before you close, save the opening again, and count the drawer as it is.";
  }
  return "$start If this day's opening was counted with $its cash, retry $it before you close, save the opening again, and count the drawer as it is. "
      'If it was not, discard $it and enter $it again today, before you close.';
}
