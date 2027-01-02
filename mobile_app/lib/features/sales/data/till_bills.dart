// Till bills: the owner's list of bills the desktop till sent that the
// server refused, or booked and flagged (server: 20270184_till_sales.sql,
// till_exceptions_list / till_exception_resolve). Pure helpers, no Flutter
// and no network: the screens, the drawer count and the Sales card all read
// through these.
//
// A line-for-line port of the web's src/lib/tillBills.js (branch
// web/till-bills): the same rules and the same words, so the phone and the
// web never describe one bill two ways. Layout is the phone boards P1 to P4
// of rust-desktop-plan/till-attention-screens.html.

import 'package:mobile_app/core/utils/money.dart';

typedef TillItem = Map<String, dynamic>;

/// Lookups the rows do not carry: names and figures by id.
class TillLookups {
  final Map<String, String> products;
  final Map<String, String> clients;
  final Map<String, String> users;

  /// till_sales rows by sale_id.
  final Map<String, Map<String, dynamic>> tillSales;

  /// till_shift_sessions rows by id.
  final Map<String, Map<String, dynamic>> shifts;

  const TillLookups({
    this.products = const {},
    this.clients = const {},
    this.users = const {},
    this.tillSales = const {},
    this.shifts = const {},
  });

  static const empty = TillLookups();
}

// ── who may see it ─────────────────────────────────────────────────────────
// The client copy of till_can_review(): the owner or a platform admin; never
// a STAFF / SALES / INVENTORY / DRIVER template login; any other (custom)
// login only with sales.edit. The server checks again on every call, so this
// only decides whether to ASK.
const _templateRoles = ['STAFF', 'SALES', 'INVENTORY', 'DRIVER'];

bool canReviewTillBills(List<String>? roles, Map<dynamic, dynamic>? permissions) {
  if (roles == null) return false;
  if (roles.contains('GLOBAL_ADMIN') || roles.contains('OWNER')) return true;
  if (roles.any(_templateRoles.contains)) return false;
  final sales = permissions?['sales'];
  final edit = sales is Map ? sales['edit'] : null;
  return edit == true || edit == 'true';
}

// ── the summary (drawer count, Sales card) ─────────────────────────────────
class TillSummary {
  final bool hasTill;
  final int openCount;
  final int refusedOpen;
  const TillSummary(
      {required this.hasTill, required this.openCount, required this.refusedOpen});

  TillSummary withCounts(int open, int refused) => TillSummary(
      hasTill: hasTill || open > 0, openCount: open, refusedOpen: refused);

  @override
  bool operator ==(Object other) =>
      other is TillSummary &&
      other.hasTill == hasTill &&
      other.openCount == openCount &&
      other.refusedOpen == refusedOpen;

  @override
  int get hashCode => Object.hash(hasTill, openCount, refusedOpen);

  @override
  String toString() => 'TillSummary($hasTill, $openCount, $refusedOpen)';
}

enum TillTone { bad, warn }

/// { label, tone } for the count beside "Till bills", or null for none. Red
/// while any bill is refused, amber when only flagged, gone at 0 or unknown.
({String label, TillTone tone})? tillMenuBadge(TillSummary? s) {
  if (s == null || !s.hasTill || s.openCount <= 0) return null;
  return (
    label: s.openCount > 999 ? '999+' : '${s.openCount}',
    tone: s.refusedOpen > 0 ? TillTone.bad : TillTone.warn,
  );
}

/// The red card shows only while a refused bill is open; flagged-only shops
/// get the quiet grey line instead.
bool showsRefusedBanner(TillSummary? s) =>
    s != null && s.hasTill && s.refusedOpen > 0;

bool showsFlaggedLine(TillSummary? s) =>
    s != null && s.hasTill && s.refusedOpen <= 0 && s.openCount > 0;

/// The web banner's sentence (kept for parity; the phone card uses the
/// two short lines below).
String refusedBannerText(TillSummary s) {
  final refused = s.refusedOpen < 0 ? 0 : s.refusedOpen;
  final flagged = (s.openCount - refused) < 0 ? 0 : s.openCount - refused;
  final head = refused == 1
      ? '1 bill from your tills was refused. It is not in your sales yet.'
      : '$refused bills from your tills were refused. They are not in your sales yet.';
  final tail = flagged > 0
      ? ' $flagged more ${flagged == 1 ? 'is' : 'are'} booked but flagged.'
      : '';
  return head + tail;
}

/// Board P1, red card: "2 till bills refused".
String refusedCardTitle(TillSummary s) =>
    s.refusedOpen == 1 ? '1 till bill refused' : '${s.refusedOpen} till bills refused';

/// Board P1, red card second line: "Not in your sales yet · 6 more to check".
String refusedCardSub(TillSummary s) {
  final flagged = s.openCount - s.refusedOpen;
  return flagged > 0
      ? 'Not in your sales yet · $flagged more to check'
      : 'Not in your sales yet';
}

/// Board P1, flagged only: "6 till bills to check".
String flaggedLineText(TillSummary s) =>
    s.openCount == 1 ? '1 till bill to check' : '${s.openCount} till bills to check';

// ── one row ────────────────────────────────────────────────────────────────
bool isRefused(TillItem? item) => item?['kind'] == 'REFUSED';

bool isShift(TillItem? item) =>
    item?['op'] == 'SHIFT_CLOSE' || item?['op'] == 'SHIFT_OPEN';

double? _num(Object? v) {
  if (v == null || v == '') return null;
  if (v is num) return v.isFinite ? v.toDouble() : null;
  final n = double.tryParse('$v');
  return n != null && n.isFinite ? n : null;
}

/// ₹1,385.10, as the web's formatCurrency.
String tillMoney(Object? v) => Money.inrExact(_num(v) ?? 0);

/// "2", "1.5", "" for no number.
String tillQty(Object? v) {
  final n = _num(v);
  if (n == null) return '';
  if (n == n.roundToDouble()) return '${n.round()}';
  final r = (n * 1000).round() / 1000;
  return r == r.roundToDouble() ? '${r.round()}' : '$r';
}

Map<String, dynamic> _map(Object? v) =>
    v is Map ? Map<String, dynamic>.from(v) : const <String, dynamic>{};

List<Map<String, dynamic>> _list(Object? v) => v is List
    ? v.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
    : const [];

String? _str(Object? v) {
  if (v == null) return null;
  final s = '$v';
  return s.isEmpty ? null : s;
}

/// "C1" from "C1/26-27/1482"; null when the number has no prefix.
String? tillPrefix(Object? billNo) {
  final m = RegExp(r'^([A-Za-z][0-9]{1,3})/').firstMatch('${billNo ?? ''}');
  return m?.group(1)!.toUpperCase();
}

/// The till a row came from. Bill rows carry it in their number; a shift row
/// has only the device id, so the prefix is borrowed from any other row of
/// the same device. Null = not known.
String? tillOf(TillItem? item, [Map<String, String> devicePrefix = const {}]) =>
    tillPrefix(item?['bill_no']) ??
    (item?['device_id'] != null ? devicePrefix['${item!['device_id']}'] : null);

/// device_id -> prefix, from every row that has both.
Map<String, String> devicePrefixes(List<TillItem>? items) {
  final out = <String, String>{};
  for (final it in items ?? const <TillItem>[]) {
    final p = tillPrefix(it['bill_no']);
    final d = _str(it['device_id']);
    if (p != null && d != null && !out.containsKey(d)) out[d] = p;
  }
  return out;
}

const _opWord = {
  'VOID': 'Void',
  'RETURN': 'Return',
  'SHIFT_OPEN': 'Shift open',
  'SHIFT_CLOSE': 'Shift close',
};

/// The bill column: its number, or what the row is when it has none.
String billLabel(TillItem? item) {
  final op = item?['op'];
  if (op == 'SHIFT_CLOSE' || op == 'SHIFT_OPEN') return _opWord[op]!;
  final no = _str(item?['bill_no']) ?? _str(_map(item?['payload'])['bill_no']) ?? '';
  if (op == 'VOID' || op == 'RETURN') return no.isNotEmpty ? '${_opWord[op]} of $no' : _opWord[op]!;
  return no.isNotEmpty ? no : 'Bill';
}

/// Board P2 line 2 uses the end of the number: "1482" from "C1/26-27/1482".
String billShortNo(TillItem item) {
  if (isShift(item)) return billLabel(item);
  final no = _str(item['bill_no']) ?? _str(_map(item['payload'])['bill_no']);
  if (no == null) return billLabel(item);
  final i = no.lastIndexOf('/');
  final end = i >= 0 ? no.substring(i + 1) : no;
  final op = item['op'];
  return (op == 'VOID' || op == 'RETURN') ? '${_opWord[op]} of $end' : end;
}

final _stockMsg = RegExp(
    r'^NEGATIVE_STOCK_BLOCKED:\s*(.+?) has (-?[0-9.]+) in stock and this bill needs (-?[0-9.]+)\s*$');

({String name, double? have, double? want})? parseStockRefusal(Object? message) {
  final m = _stockMsg.firstMatch('${message ?? ''}');
  if (m == null) return null;
  return (name: m.group(1)!, have: _num(m.group(2)), want: _num(m.group(3)));
}

class RefusalInfo {
  final String title;
  final String? sub;
  final List<String> todo;
  const RefusalInfo(this.title, this.sub, this.todo);
}

const _sendAgain =
    'Then on the till, open Waiting bills, pick this bill and choose Send again. It books itself and leaves this list.';
const _refusal = <String, RefusalInfo>{
  'NEGATIVE_STOCK_BLOCKED': RefusalInfo('Not enough stock', 'Your shop stops sales below zero',
      ['Add the stock for the item (a purchase or a stock count).', _sendAgain]),
  'CREDIT_LIMIT_EXCEEDED': RefusalInfo('Customer is over their credit limit',
      'The till was online, so the limit was kept',
      ['Collect a payment from the customer, or raise their limit on the client.', _sendAgain]),
  'BILL_NO_TAKEN': RefusalInfo('Bill number already used', null,
      ['Two bills cannot share a number. Call support with the code below.']),
  'TILL_CUSTOMER_UNKNOWN': RefusalInfo('Customer not on the server yet',
      'The till had not sent the customer first',
      ['Open the till and let it connect, so it sends the customer first.', _sendAgain]),
  'TILL_PRODUCT_UNKNOWN': RefusalInfo('An item is not in your products',
      'The bill names an item this shop does not have',
      ['Check the item on the till. If it was deleted here by mistake, call support with the code below.']),
  'TILL_UNPAID_NEEDS_CUSTOMER': RefusalInfo('Money owed with no customer named',
      'A bill with money still to pay needs a customer',
      ['On the till, add the customer to the bill, then send it again.']),
  'TILL_LOCATION_UNKNOWN': RefusalInfo('Stock location not found',
      'The till names a location this shop does not have',
      ["Check the till's stock location in its settings, then send it again."]),
  'TILL_DEVICE_UNKNOWN': RefusalInfo('Till not registered to this shop', null,
      ['Sign the till in to this shop again. If it still happens, call support with the code below.']),
  'TILL_BILL_SERIES_MISMATCH': RefusalInfo(
      "Bill number not in this till's series", null, ['Call support with the code below.']),
  'BILL_NO_INVALID':
      RefusalInfo('Bill number not in the right form', null, ['Call support with the code below.']),
  'BILL_NO_WRONG_YEAR': RefusalInfo('Bill number has the wrong year',
      "The year in the number is not the bill's year",
      ['Check the date and time on the till PC, then call support with the code below.']),
  'BILL_NO_UNKNOWN_SERIES':
      RefusalInfo('Bill number series not known', null, ['Call support with the code below.']),
  'TILL_SALE_ID_TAKEN':
      RefusalInfo('Bill id already used', null, ['Call support with the code below.']),
  'TILL_BILL_INVALID': RefusalInfo('The bill was incomplete', null,
      ["Call support with the code below. The server's words are shown above."]),
  'ACCESS_DENIED': RefusalInfo('The till was not allowed to send this',
      'Its login has no access to this shop',
      ['Sign the till in again with a login of this shop, then send it again.']),
};
const _refusalDefault = RefusalInfo('The server refused this', null,
    ["Call support with the code below. The server's words are shown above."]);

RefusalInfo refusalInfo(Object? code) => _refusal['$code'] ?? _refusalDefault;

String? _attemptsNote(TillItem? item) {
  final a = _num(item?['attempts']);
  return a != null && a > 1 ? 'sent ${tillQty(a)} times' : null;
}

String? _join(List<String?> xs) {
  final s = xs.whereType<String>().where((x) => x.isNotEmpty).join(' · ');
  return s.isEmpty ? '' : s;
}

const _methodWord = {
  'CASH': 'Cash',
  'UPI': 'UPI',
  'CARD': 'Card',
  'BANK': 'Bank',
  'CHEQUE': 'Cheque',
  'CREDIT': 'Credit',
};

String methodWord(Object? m) =>
    _methodWord['${m ?? ''}'.toUpperCase()] ?? (m == null ? '' : '$m');

/// One payment method's expected / counted / difference from a shift flag.
({String method, double expected, double counted, double difference})? shiftLine(
    Map<String, dynamic>? detail, String method) {
  final e = _num(_map(detail?['expected_server'])[method]);
  final c = _num(_map(detail?['counted'])[method]);
  final df = _num(_map(detail?['difference'])[method]);
  if (e == null && c == null && df == null) return null;
  return (
    method: method,
    expected: e ?? 0,
    counted: c ?? 0,
    difference: df ?? ((c ?? 0) - (e ?? 0)),
  );
}

/// Every method in a shift flag, cash first.
List<({String method, double expected, double counted, double difference})> shiftLines(
    Map<String, dynamic>? detail) {
  final keys = <String>{
    ..._map(detail?['expected_server']).keys,
    ..._map(detail?['counted']).keys,
    ..._map(detail?['difference']).keys,
  };
  const order = ['CASH', 'UPI', 'CARD', 'BANK', 'CHEQUE'];
  int rank(String k) => order.contains(k) ? order.indexOf(k) : 99 + order.length;
  final sorted = keys.toList()..sort((a, b) => rank(a).compareTo(rank(b)));
  return [for (final k in sorted) ?shiftLine(detail, k)];
}

/// The plain reason for one row: (title, sub). Built from code + detail,
/// never the raw server message (that is shown, small, on the bill).
({String title, String? sub}) describeItem(TillItem? item,
    [TillLookups lk = TillLookups.empty]) {
  final d = _map(item?['detail']);
  final sentNote = _attemptsNote(item);

  if (isRefused(item)) {
    final code = item!['code'];
    final info = refusalInfo(code);
    final op = item['op'];
    final prefix = op != null && op != 'SALE' ? '${_opWord[op] ?? 'Item'} refused: ' : '';
    if (code == 'NEGATIVE_STOCK_BLOCKED') {
      final s = parseStockRefusal(item['message']);
      if (s != null) {
        final title = (s.have ?? 0) <= 0
            ? '${s.name} had no stock left'
            : '${s.name} had only ${tillQty(s.have)} in stock';
        return (title: prefix + title, sub: _join([info.sub, sentNote]));
      }
    }
    if (code == 'BILL_NO_TAKEN') {
      final no = _str(item['bill_no']) ?? _str(_map(item['payload'])['bill_no']);
      return (
        title: prefix + info.title,
        sub: _join([no != null ? 'Another bill of this shop has $no' : null, sentNote]),
      );
    }
    return (title: prefix + info.title, sub: _join([info.sub, sentNote]));
  }

  switch (item?['kind']) {
    case 'STOCK_BELOW_ZERO':
      final lines = _list(d['lines']);
      final first = lines.isEmpty ? null : lines.first;
      final more = lines.length > 1 ? ' and ${lines.length - 1} more' : '';
      final had = _num(first?['had']) ?? 0;
      return (
        title: 'Sold more than the stock showed',
        sub: first == null
            ? null
            : '${_str(first['name']) ?? 'An item'}: sold ${tillQty(first['sold'])}, books had ${tillQty(had < 0 ? 0 : had)}$more',
      );
    case 'CREDIT_LIMIT_PASSED':
      final cid = _str(d['customer_id']);
      final who = (cid != null ? lk.clients[cid] : null) ?? 'The customer';
      final owes = (_num(d['owed_before']) ?? 0) + (_num(d['this_bill_adds']) ?? 0);
      return (
        title: 'Customer passed credit limit',
        sub: '$who now owes ${tillMoney(owes)}, limit ${tillMoney(d['limit'])}',
      );
    case 'TOTAL_DIFFERS':
      final diff = (_num(d['difference']) ?? 0).abs();
      return (
        title: "Till's total was ${tillMoney(diff)} different",
        sub: "Till said ${tillMoney(d['client_total'])}; the server's total was booked ${tillMoney(d['server_total'])}",
      );
    case 'TENDER_BOOKED_DIFFERENTLY':
      final pays = _list(d['payments']);
      final split = pays.length > 1;
      final said =
          pays.map((p) => '${tillMoney(p['amount'])} ${methodWord(p['method'])}').join(' + ');
      final title = split
          ? 'Split payment booked as one'
          : d['booked_as'] == 'CREDIT'
              ? 'Part paid on a credit bill'
              : 'Paid more than the bill';
      return (
        title: title,
        sub: said.isNotEmpty ? '$said booked as ${methodWord(d['booked_as'])}' : null,
      );
    case 'SALE_TIME_NOT_KEPT':
      final booked = _str(d['booked_date']);
      return (
        title: 'Bill time not kept',
        sub: booked != null
            ? 'Booked on ${shortDateTime(booked)}; the time is when it arrived'
            : 'The time is when it arrived',
      );
    case 'DUPLICATE_DIFFERS':
      return (
        title: 'Sent twice, different',
        sub: 'The first copy is booked; the second was kept, not booked',
      );
    case 'SHIFT_DIFFERENCE':
      final cash = shiftLine(d, 'CASH');
      final prov = d['provisional'] == true ? 'Not final yet' : null;
      return (
        title: 'Drawer count did not match',
        sub: _join([
          cash != null
              ? 'Expected ${tillMoney(cash.expected)} cash, counted ${tillMoney(cash.counted)}'
              : null,
          prov,
        ]),
      );
    default:
      return (title: 'Worth a look', sub: null);
  }
}

/// The amount column. Refused: the till's own total (the bill is not
/// booked). Flagged bill: the booked total (a lookup). Shift: the cash
/// difference in words. Null = not known; the cell stays empty.
String? amountOf(TillItem? item, [TillLookups lk = TillLookups.empty]) {
  if (isRefused(item)) {
    final t = _num(_map(item!['payload'])['client_total']);
    return t == null ? null : tillMoney(t);
  }
  if (item?['kind'] == 'SHIFT_DIFFERENCE') {
    final cash = shiftLine(_map(item!['detail']), 'CASH');
    if (cash == null || cash.difference == 0) return null;
    return 'Cash ${tillMoney(cash.difference.abs())} ${cash.difference < 0 ? 'short' : 'over'}';
  }
  if (item?['kind'] == 'CREDIT_LIMIT_PASSED') {
    final d = _map(item!['detail']);
    final over = (_num(d['owed_before']) ?? 0) +
        (_num(d['this_bill_adds']) ?? 0) -
        (_num(d['limit']) ?? 0);
    if (over > 0) return tillMoney(over);
  }
  final sid = _str(item?['sale_id']);
  final booked = sid != null ? _num(lk.tillSales[sid]?['server_total']) : null;
  return booked == null ? null : tillMoney(booked);
}

/// The cashier's name, when it can be known.
String? cashierOf(TillItem? item, [TillLookups lk = TillLookups.empty]) {
  final sid = _str(item?['sale_id']);
  final id = _str(_map(item?['payload'])['cashier_id']) ??
      (sid != null ? _str(lk.tillSales[sid]?['cashier_id']) : null) ??
      (isShift(item) ? _str(lk.shifts['${item!['ref_id']}']?['cashier_id']) : null);
  return id == null ? null : lk.users[id];
}

/// When the bill was made (or the shift closed), else when it first came.
String? whenOf(TillItem? item, [TillLookups lk = TillLookups.empty]) {
  final sid = _str(item?['sale_id']);
  return _str(_map(item?['payload'])['billed_at']) ??
      (sid != null ? _str(lk.tillSales[sid]?['billed_at']) : null) ??
      (isShift(item) ? _str(lk.shifts['${item!['ref_id']}']?['closed_at']) : null) ??
      _str(item?['first_at']);
}

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "4:30 pm", on this phone's clock.
String clockTime(DateTime t) {
  final l = t.toLocal();
  final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
  return '$h:${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'am' : 'pm'}';
}

/// "2 Oct, 4:30 pm". A date alone ("2026-10-02") gives "2 Oct".
String shortDateTime(Object? value) {
  final s = _str(value);
  if (s == null) return '';
  final d = DateTime.tryParse(s);
  if (d == null) return s;
  if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s)) return '${d.day} ${_mon[d.month - 1]}';
  final l = d.toLocal();
  return '${l.day} ${_mon[l.month - 1]}, ${clockTime(l)}';
}

/// "Today, 11:42 am" / "Yesterday, 9:05 pm" / "2 Oct, 4:30 pm".
String whenLabel(Object? value, DateTime now) {
  final s = _str(value);
  if (s == null) return '';
  final d = DateTime.tryParse(s);
  if (d == null) return '';
  final l = d.toLocal();
  final n = now.toLocal();
  final day = DateTime(l.year, l.month, l.day);
  final today = DateTime(n.year, n.month, n.day);
  if (day == today) return 'Today, ${clockTime(l)}';
  if (day == DateTime(today.year, today.month, today.day - 1)) {
    return 'Yesterday, ${clockTime(l)}';
  }
  return shortDateTime(s);
}

/// Board P2 line 2: the time alone today, "yesterday", else "2 Oct".
String whenShort(Object? value, DateTime now) {
  final full = whenLabel(value, now);
  if (full.startsWith('Today, ')) return full.substring(7);
  if (full.startsWith('Yesterday, ')) return 'yesterday';
  final comma = full.indexOf(',');
  return comma > 0 ? full.substring(0, comma) : full;
}

/// How long it has waited: now − first_at, "15 min", "2 h", "3 d".
String waitingLabel(Object? firstAt, DateTime now) {
  final d = DateTime.tryParse('${firstAt ?? ''}');
  if (d == null) return '';
  var mins = now.difference(d).inMinutes;
  if (mins < 0) mins = 0;
  if (mins < 60) return '${mins < 1 ? 1 : mins} min';
  final h = mins ~/ 60;
  if (h < 48) return '$h h';
  return '${h ~/ 24} d';
}

/// A short support reference from the row's id: "7f3a-91c2".
String supportRef(Object? id) {
  final hex = '${id ?? ''}'.replaceAll('-', '');
  return hex.length >= 8 ? '${hex.substring(0, 4)}-${hex.substring(4, 8)}' : '${id ?? ''}';
}

// ── the list ───────────────────────────────────────────────────────────────
enum TillFilter { open, refused, flagged, done }

/// Which rows a filter shows, and the till filter ('all' or a prefix).
List<TillItem> filterItems(List<TillItem>? items,
    {TillFilter filter = TillFilter.open,
    String till = 'all',
    Map<String, String> devicePrefix = const {}}) {
  return (items ?? const <TillItem>[]).where((it) {
    if (filter == TillFilter.done) {
      if (it['status'] != 'RESOLVED') return false;
    } else {
      if (it['status'] != 'OPEN') return false;
      if (filter == TillFilter.refused && !isRefused(it)) return false;
      if (filter == TillFilter.flagged && isRefused(it)) return false;
    }
    if (till != 'all' && tillOf(it, devicePrefix) != till) return false;
    return true;
  }).toList();
}

class TillGroup {
  final String key;
  final String label;
  final List<TillItem> items;
  const TillGroup(this.key, this.label, this.items);
}

/// Refused first (their own group), then flagged; each newest first.
List<TillGroup> groupItems(List<TillItem>? items) {
  int byNewest(TillItem a, TillItem b) =>
      '${b['last_at'] ?? ''}'.compareTo('${a['last_at'] ?? ''}');
  final all = items ?? const <TillItem>[];
  final refused = all.where(isRefused).toList()..sort(byNewest);
  final flagged = all.where((i) => !isRefused(i)).toList()..sort(byNewest);
  return [
    if (refused.isNotEmpty) TillGroup('refused', 'Refused · not in your books', refused),
    if (flagged.isNotEmpty) TillGroup('flagged', 'Flagged · booked, worth a look', flagged),
  ];
}

/// Every till prefix seen in the rows.
List<String> tillsIn(List<TillItem>? items, [Map<String, String> devicePrefix = const {}]) =>
    ({for (final i in items ?? const <TillItem>[]) tillOf(i, devicePrefix)}
          ..remove(null))
        .cast<String>()
        .toList()
      ..sort();

/// The ids the list needs names / figures for.
({
  List<String> products,
  List<String> clients,
  List<String> users,
  List<String> sales,
  List<String> shifts
}) lookupIds(List<TillItem>? items) {
  final products = <String>{}, clients = <String>{}, users = <String>{};
  final sales = <String>{}, shifts = <String>{};
  for (final it in items ?? const <TillItem>[]) {
    final p = _map(it['payload']);
    for (final l in _list(p['lines'])) {
      if (_str(l['product_id']) case final id?) products.add(id);
    }
    if (_str(p['customer_id']) case final id?) clients.add(id);
    if (_str(p['cashier_id']) case final id?) users.add(id);
    if (_str(_map(it['detail'])['customer_id']) case final id?) clients.add(id);
    if (!isRefused(it)) {
      if (_str(it['sale_id']) case final id?) sales.add(id);
    }
    if (isShift(it)) {
      if (_str(it['ref_id']) case final id?) shifts.add(id);
    }
  }
  return (
    products: products.toList(),
    clients: clients.toList(),
    users: users.toList(),
    sales: sales.toList(),
    shifts: shifts.toList(),
  );
}

/// The product a NEGATIVE_STOCK_BLOCKED refusal is about: the line whose name
/// (on the bill, else the product's own) matches the server's message.
String? refusedProductId(TillItem? item, [TillLookups lk = TillLookups.empty]) {
  if (item?['code'] != 'NEGATIVE_STOCK_BLOCKED') return null;
  final s = parseStockRefusal(item!['message']);
  final lines = _list(_map(item['payload'])['lines']);
  if (s != null) {
    final want = s.name.trim().toLowerCase();
    for (final l in lines) {
      final name = _str(l['name']) ?? lk.products['${l['product_id']}'] ?? '';
      if (name.trim().toLowerCase() == want) return _str(l['product_id']);
    }
  }
  return lines.length == 1 ? _str(lines.first['product_id']) : null;
}

/// "How it was closed", from the free-text note the server keeps.
String dealtWithLabel(TillItem? item) {
  final note = '${item?['resolution_note'] ?? ''}'.trim();
  if (note == 'Accepted when sent again') return 'Booked when sent again';
  if (note == 'Count matched once every bill arrived') {
    return 'Count matched once every bill arrived';
  }
  if (isRefused(item)) return note.isNotEmpty ? 'Set aside: $note' : 'Set aside';
  return note.isNotEmpty ? 'Seen: $note' : 'Marked as seen';
}

/// Said when a set aside / mark as seen got no answer: it may have landed,
/// and the call is safe to repeat (the server answers duplicate: true).
const tillNoAnswerText =
    'No answer from the server. It may have gone through: check again, or try once more (it is safe to repeat).';

/// The words for a failed set aside / mark as seen. [transport] = no answer
/// came back (the phone's own failure classifier decides). A server refusal
/// carries its own reason.
String writeErrorText(String? serverMessage, {required bool transport}) {
  final msg = (serverMessage ?? '').trim();
  if (transport || msg.isEmpty) return tillNoAnswerText;
  return 'The server said: $msg';
}
