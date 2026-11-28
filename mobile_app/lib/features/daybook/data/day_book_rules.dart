/// The Day Book's money rules, ported from web `src/lib/dayBook.js` and
/// `src/lib/dayBookView.js` so the phone and the web show the same figures
/// for the same day. Pure functions over rows keyed by their Postgres column
/// names; the repository reads the rows, this decides what they mean.
///
/// What counts as cash lives in ONE place, [dayCashFlow], used for the day
/// itself and for every day a carried opening replays.
///
/// Keep in step with the web files. test/day_book_rules_test.dart mirrors
/// the web tests' fixtures figure for figure.
library;

import 'package:mobile_app/core/utils/non_cash_expenses.dart';
import 'daybook_models.dart';

/// The store id that means "all stores" on a day_book row.
const kAllStores = '00000000-0000-0000-0000-000000000000';

double _n(Object? v) =>
    v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;
String _day(Object? v) {
  final s = '${v ?? ''}';
  return s.length >= 10 ? s.substring(0, 10) : s;
}

String _up(Object? v) => '${v ?? ''}'.trim().toUpperCase();
bool _isCashM(Object? m) => (_up(m).isEmpty ? 'CASH' : _up(m)) == 'CASH';

// ── dayBook.js ─────────────────────────────────────────────────────────────

/// True when the sale was written to on a later day than it was made.
bool settledLater(Map<String, dynamic> s) {
  final d = _day(s['date']);
  final u = _day(s['updated_at']);
  return d.isNotEmpty && u.isNotEmpty && u.compareTo(d) > 0;
}

/// Money received for this sale ON ITS OWN DATE. A credit sale settled later
/// contributes nothing to its own day (the settlement is counted on the day
/// it arrived, from client_payments).
double receivedOnDay(Map<String, dynamic> s) {
  final total = _n(s['totalAmount']);
  final method = _up(s['paymentMethod']);
  if (method == 'CREDIT' && settledLater(s)) return 0;
  final status = _up(s['paymentStatus'] ?? s['status']);
  if (status == 'PAID' || status == 'COMPLETED') return total;
  final rawPaid = s['paidAmount'] ?? s['paid_amount'];
  if (rawPaid == null && method != 'CREDIT') return total;
  final paid = _n(rawPaid);
  return paid < total ? paid : total;
}

/// Methods that land in a bank-type account rather than the drawer. CREDIT
/// is deliberately absent: it is settled later, not received now.
const kBankMethods = [
  'BANK',
  'UPI',
  'TRANSFER',
  'NEFT',
  'RTGS',
  'CARD',
  'CHEQUE',
];
bool isBankMethod(Object? m) => kBankMethods.contains(_up(m));

/// Sale money that reached the drawer on a day, from the ledger
/// (account_transactions, ref SALE), split by where it landed. OUT is a
/// reversal and reduces the day; an unknown mode is left out of both.
({double cash, double bank, double total}) saleReceiptsByMode(
  Iterable<Map<String, dynamic>> rows,
) {
  double cash = 0, bank = 0;
  for (final r in rows) {
    final signed = _up(r['direction'] ?? 'IN') == 'OUT'
        ? -_n(r['amount'])
        : _n(r['amount']);
    final mode = _up(r['mode']).isEmpty ? 'CASH' : _up(r['mode']);
    if (mode == 'CASH') {
      cash += signed;
    } else if (isBankMethod(mode)) {
      bank += signed;
    }
  }
  return (cash: cash, bank: bank, total: cash + bank);
}

/// A day's expenses split by where the money went; total = cash + bank +
/// nonCash. Cash is method CASH (or none); non-cash is ADVANCE / ADJUSTMENT
/// (on the phone's offline cache, which holds no method, the server's
/// advance ids); every other method is bank.
({double total, double cash, double bank, double nonCash}) expensesByMoney(
  Iterable<Map<String, dynamic>> rows,
) {
  double total = 0, cash = 0, nonCash = 0;
  for (final e in rows) {
    final a = _n(e['amount']);
    total += a;
    final method = e['payment_method'] as String?;
    if (isNonCashExpense(method: method, id: e['id'] as String?)) {
      nonCash += a;
    } else if (_isCashM(method)) {
      cash += a;
    }
  }
  return (
    total: total,
    cash: cash,
    bank: total - cash - nonCash,
    nonCash: nonCash,
  );
}

/// Staff advance money (account_transactions, ref STAFF_ADVANCE): given =
/// OUT, paid back = IN, split by the mode it was posted with.
({double cashIn, double cashOut, double bankIn, double bankOut})
staffAdvanceMoney(Iterable<Map<String, dynamic>> rows) {
  double cashIn = 0, cashOut = 0, bankIn = 0, bankOut = 0;
  for (final t in rows) {
    if (_up(t['ref_type']) != 'STAFF_ADVANCE') continue;
    final a = _n(t['amount']);
    final cash = _isCashM(t['mode']);
    final inn = _up(t['direction']) == 'IN';
    if (cash && inn) cashIn += a;
    if (cash && !inn) cashOut += a;
    if (!cash && inn) bankIn += a;
    if (!cash && !inn) bankOut += a;
  }
  return (cashIn: cashIn, cashOut: cashOut, bankIn: bankIn, bankOut: bankOut);
}

/// The rows of ONE drawer: the phone has no store picker, so the all-stores
/// drawer (location empty or the all-stores id), as web with no store chosen.
List<DayBookRecord> drawerRows(Iterable<DayBookRecord> rows) =>
    rows.where((r) => (r.locationId ?? kAllStores) == kAllStores).toList();

/// The day a carried opening starts from: the most recent CLOSED day
/// strictly before [selectedDate]. Pass one drawer's rows. Null when none.
DayBookRecord? carryAnchor(String selectedDate, Iterable<DayBookRecord> rows) {
  final target = _day(selectedDate);
  if (target.isEmpty) return null;
  final closed =
      rows
          .where(
            (r) =>
                r.isClosed &&
                _day(r.date).isNotEmpty &&
                _day(r.date).compareTo(target) < 0,
          )
          .toList()
        ..sort((a, b) => _day(b.date).compareTo(_day(a.date)));
  return closed.isEmpty ? null : closed.first;
}

/// The cash a day starts with when nobody opened it: the last counted close
/// (physical cash, else the computed close), plus the net of every day after
/// it and before [selectedDate]. Null when the drawer was never closed.
({double opening, String from, bool counted})? carriedOpening(
  String selectedDate,
  Iterable<DayBookRecord> rows,
  Map<String, double> netByDay,
) {
  final target = _day(selectedDate);
  final anchor = carryAnchor(target, rows);
  if (anchor == null) return null;
  final from = _day(anchor.date);
  var bal = anchor.physicalCash ?? anchor.closingBalance;
  final days =
      netByDay.keys
          .where((d) => d.compareTo(from) > 0 && d.compareTo(target) < 0)
          .toList()
        ..sort();
  for (final d in days) {
    bal += netByDay[d] ?? 0;
  }
  return (opening: bal, from: from, counted: anchor.physicalCash != null);
}

// ── dayBookView.js ─────────────────────────────────────────────────────────

/// One day's money rows (or the in-between days', for a carried opening).
class DayRows {
  final List<Map<String, dynamic>> sales;
  final List<Map<String, dynamic>> expenses;
  final List<Map<String, dynamic>> clientPayments;
  final List<Map<String, dynamic>> purchases;
  final List<Map<String, dynamic>> supplierPayments;

  /// account_transactions, ref SALE: sale money by the day it arrived.
  final List<Map<String, dynamic>> saleReceipts;

  /// account_transactions, ref STAFF_ADVANCE.
  final List<Map<String, dynamic>> advanceMoves;

  const DayRows({
    this.sales = const [],
    this.expenses = const [],
    this.clientPayments = const [],
    this.purchases = const [],
    this.supplierPayments = const [],
    this.saleReceipts = const [],
    this.advanceMoves = const [],
  });

  static const empty = DayRows();

  /// Only the rows dated [test] accepts.
  DayRows where(bool Function(String day) test) {
    List<Map<String, dynamic>> f(List<Map<String, dynamic>> l) =>
        l.where((r) => test(_day(r['date']))).toList();
    return DayRows(
      sales: f(sales),
      expenses: f(expenses),
      clientPayments: f(clientPayments),
      purchases: f(purchases),
      supplierPayments: f(supplierPayments),
      saleReceipts: f(saleReceipts),
      advanceMoves: f(advanceMoves),
    );
  }

  /// The distinct days these rows fall on.
  Set<String> get days => {
    for (final l in [
      sales,
      expenses,
      clientPayments,
      purchases,
      supplierPayments,
      saleReceipts,
      advanceMoves,
    ])
      for (final r in l) _day(r['date']),
  }..remove('');
}

/// THE Day Book cash rule: what one day's rows put into and took out of the
/// drawer, with bank/UPI and credit beside it, never inside it.
///
///  in  = sale receipts taken in CASH (ledger, by the day received)
///      + cash client collections
///      + money taken at the counter on a CREDIT sale
///      + staff advances paid back in cash
///  out = cash expenses + cash purchases + cash supplier payments
///      + staff advances given in cash
/// ADVANCE / ADJUSTMENT expenses moved no money: in neither cash nor bank.
class DayCashFlow {
  final double cashSales, bankSales, creditSales, creditPaid;
  final double cashCollect, bankCollect;
  final double cashIn, bankIn, totalReceipts;
  final double totalExpenses, cashExpenses, bankExpenses, nonCashExpenses;
  final double advanceCashIn, advanceBankIn, advanceCashOut, advanceBankOut;
  final double cashPurchPaid,
      bankPurchPaid,
      cashSupPay,
      bankSupPay,
      totalPurchPaid;
  final double cashOut, bankOut, totalPayments;
  const DayCashFlow({
    required this.cashSales,
    required this.bankSales,
    required this.creditSales,
    required this.creditPaid,
    required this.cashCollect,
    required this.bankCollect,
    required this.cashIn,
    required this.bankIn,
    required this.totalReceipts,
    required this.totalExpenses,
    required this.cashExpenses,
    required this.bankExpenses,
    required this.nonCashExpenses,
    required this.advanceCashIn,
    required this.advanceBankIn,
    required this.advanceCashOut,
    required this.advanceBankOut,
    required this.cashPurchPaid,
    required this.bankPurchPaid,
    required this.cashSupPay,
    required this.bankSupPay,
    required this.totalPurchPaid,
    required this.cashOut,
    required this.bankOut,
    required this.totalPayments,
  });
  double get net => cashIn - cashOut;
}

double _sum(
  Iterable<Map<String, dynamic>> rows,
  double Function(Map<String, dynamic>) f,
) => rows.fold(0.0, (t, r) => t + f(r));
double _amt(Map<String, dynamic> r) => _n(r['amount']);

DayCashFlow dayCashFlow(DayRows r) {
  final receipts = saleReceiptsByMode(r.saleReceipts);
  final creditSales = _sum(r.sales, (s) {
    final due = _n(s['totalAmount']) - receivedOnDay(s);
    return due > 0 ? due : 0;
  });
  final creditPaid = _sum(
    r.sales.where((s) => _up(s['paymentMethod']) == 'CREDIT'),
    receivedOnDay,
  );
  final cashCollect = _sum(
    r.clientPayments.where((p) => _up(p['payment_method']) == 'CASH'),
    _amt,
  );
  final bankCollect = _sum(
    r.clientPayments.where((p) => isBankMethod(p['payment_method'])),
    _amt,
  );
  final adv = staffAdvanceMoney(r.advanceMoves);
  final cashIn = receipts.cash + cashCollect + creditPaid + adv.cashIn;
  final bankIn = receipts.bank + bankCollect + adv.bankIn;

  final exp = expensesByMoney(r.expenses);
  double purchAmt(Map<String, dynamic> p) => _n(p['total_amount']);
  final cashPurchPaid = _sum(
    r.purchases.where(
      (p) =>
          (_up(p['payment_type']).isEmpty ? 'CASH' : _up(p['payment_type'])) ==
          'CASH',
    ),
    purchAmt,
  );
  final bankPurchPaid = _sum(
    r.purchases.where((p) => isBankMethod(p['payment_type'])),
    purchAmt,
  );
  final cashSupPay = _sum(
    r.supplierPayments.where((p) => _isCashM(p['payment_method'])),
    _amt,
  );
  final bankSupPay = _sum(
    r.supplierPayments.where((p) => !_isCashM(p['payment_method'])),
    _amt,
  );
  final cashOut = exp.cash + cashPurchPaid + cashSupPay + adv.cashOut;
  final bankOut = bankPurchPaid + bankSupPay + exp.bank + adv.bankOut;

  return DayCashFlow(
    cashSales: receipts.cash,
    bankSales: receipts.bank,
    creditSales: creditSales,
    creditPaid: creditPaid,
    cashCollect: cashCollect,
    bankCollect: bankCollect,
    cashIn: cashIn,
    bankIn: bankIn,
    totalReceipts: cashIn + bankIn,
    totalExpenses: exp.total,
    cashExpenses: exp.cash,
    bankExpenses: exp.bank,
    nonCashExpenses: exp.nonCash,
    advanceCashIn: adv.cashIn,
    advanceBankIn: adv.bankIn,
    advanceCashOut: adv.cashOut,
    advanceBankOut: adv.bankOut,
    cashPurchPaid: cashPurchPaid,
    bankPurchPaid: bankPurchPaid,
    cashSupPay: cashSupPay,
    bankSupPay: bankSupPay,
    totalPurchPaid: cashPurchPaid + bankPurchPaid + cashSupPay + bankSupPay,
    cashOut: cashOut,
    bankOut: bankOut,
    totalPayments: cashOut + bankOut,
  );
}

/// The carried opening for [selectedDate]: [carriedOpening] with each
/// in-between day's net from [dayCashFlow]. [gap] holds those days' rows
/// (out-of-range ones are ignored), days with no day_book row included.
({double opening, String from, bool counted})? carriedOpeningFor({
  required String selectedDate,
  required List<DayBookRecord> dayBook,
  DayRows gap = DayRows.empty,
}) {
  final drawer = drawerRows(dayBook);
  final anchor = carryAnchor(selectedDate, drawer);
  if (anchor == null) return null;
  final from = _day(anchor.date);
  final target = _day(selectedDate);
  final inGap = gap.where(
    (d) => d.compareTo(from) > 0 && d.compareTo(target) < 0,
  );
  final netByDay = <String, double>{
    for (final d in inGap.days) d: dayCashFlow(inGap.where((x) => x == d)).net,
  };
  return carriedOpening(selectedDate, [anchor], netByDay);
}

DateTime _at(Object? createdAt, String selectedDate) =>
    DateTime.tryParse('${createdAt ?? ''}') ??
    DateTime.tryParse('${selectedDate}T12:00:00') ??
    DateTime.now();

/// The selected day's ledger, as web's buildDayLedger. [day] holds the day's
/// rows; [gap] the in-between days' rows for the carried opening.
DayBookLedger buildDayLedger({
  required String selectedDate,
  required DayRows day,
  required List<DayBookRecord> dayBook,
  DayRows gap = DayRows.empty,
  bool fromCache = false,
  int unsyncedEntries = 0,
}) {
  final onDay = day.where((d) => d == selectedDate);
  final drawer = drawerRows(dayBook);
  final record = drawer.where((r) => _day(r.date) == selectedDate).firstOrNull;
  final prev = ([...drawer]..sort((a, b) => b.date.compareTo(a.date)))
      .where((r) => _day(r.date).compareTo(selectedDate) < 0)
      .firstOrNull;

  final flow = dayCashFlow(onDay);
  final carried = record != null
      ? null
      : carriedOpeningFor(
          selectedDate: selectedDate,
          dayBook: dayBook,
          gap: gap,
        );
  final openingBal = record?.openingBalance ?? carried?.opening ?? 0;
  final closingBal = openingBal + flow.cashIn - flow.cashOut;

  // ── Transaction log ──
  final entries = <DayBookEntry>[];
  for (final s in onDay.sales) {
    final tot = _n(s['totalAmount']);
    final got = receivedOnDay(s);
    final due = tot - got > 0 ? tot - got : 0.0;
    final method = _up(s['paymentMethod']).isEmpty
        ? 'CASH'
        : _up(s['paymentMethod']);
    final items = (s['items'] is List ? s['items'] as List : const [])
        .map(
          (i) =>
              i is Map ? (i['name'] ?? i['productName'] ?? '').toString() : '',
        )
        .where((n) => n.isNotEmpty)
        .take(3)
        .join(', ');
    final cust = s['customerInfo'] is Map ? s['customerInfo'] as Map : null;
    final name = (cust?['name'] ?? cust?['customerName']) as String?;
    final note = due > 0
        ? '$items${items.isEmpty ? '' : ' · '}Paid ${Money0.f(got)} of ${Money0.f(tot)} · due ${Money0.f(due)}'
        : items;
    final syncNote = s['_note'] as String?;
    entries.add(
      DayBookEntry(
        id: '${s['id'] ?? ''}',
        type: method == 'CREDIT' ? EntryType.creditSale : EntryType.income,
        category: 'Sale',
        title: name != null && name.isNotEmpty
            ? 'Sale — $name'
            : 'Sale (Walk-in)',
        note: [
          syncNote,
          note,
        ].whereType<String>().where((x) => x.isNotEmpty).join(' · '),
        method: methodKindFromString(method),
        methodLabel: method,
        amount: got,
        createdAt: _at(s['created_at'], selectedDate),
      ),
    );
  }
  for (final p in onDay.clientPayments) {
    final m = _up(p['payment_method']).isEmpty
        ? 'CASH'
        : _up(p['payment_method']);
    entries.add(
      DayBookEntry(
        id: '${p['id'] ?? ''}',
        type: EntryType.income,
        category: 'Collection',
        title: 'Client Collection',
        note: p['notes'] as String?,
        method: methodKindFromString(m),
        methodLabel: m,
        amount: _amt(p),
        createdAt: _at(p['created_at'], selectedDate),
      ),
    );
  }
  for (final e in onDay.expenses) {
    final locked = lockedExpenseLabel(
      method: e['payment_method'] as String?,
      id: e['id'] as String?,
    );
    final m = _up(e['payment_method']).isEmpty
        ? 'CASH'
        : _up(e['payment_method']);
    entries.add(
      DayBookEntry(
        id: '${e['id'] ?? ''}',
        type: EntryType.expense,
        category: (e['category'] as String?) ?? 'Expense',
        title: (e['category'] as String?) ?? 'Expense',
        note: locked != null
            ? '$locked · no money moved'
            : e['note'] as String?,
        method: locked != null ? MethodKind.other : methodKindFromString(m),
        methodLabel: locked != null ? 'NO MONEY MOVED' : m,
        amount: _amt(e),
        createdAt: _at(e['created_at'], selectedDate),
      ),
    );
  }
  for (final t in onDay.advanceMoves) {
    final inn = _up(t['direction']) == 'IN';
    final m = _up(t['mode']).isEmpty ? 'CASH' : _up(t['mode']);
    entries.add(
      DayBookEntry(
        id: '${t['id'] ?? ''}',
        type: inn ? EntryType.income : EntryType.expense,
        category: 'Staff advance',
        title: inn ? 'Staff advance paid back' : 'Staff advance given',
        note: t['note'] as String?,
        method: methodKindFromString(m),
        methodLabel: m,
        amount: _amt(t),
        createdAt: _at(t['created_at'], selectedDate),
      ),
    );
  }
  for (final p in onDay.purchases) {
    final m = _up(p['payment_type']).isEmpty ? 'CASH' : _up(p['payment_type']);
    entries.add(
      DayBookEntry(
        id: '${p['id'] ?? ''}',
        type: EntryType.expense,
        category: 'Purchase',
        title: 'Purchase Payment',
        note: 'Supplier payment',
        method: methodKindFromString(m),
        methodLabel: m,
        amount: _n(p['total_amount']),
        createdAt: _at(p['created_at'], selectedDate),
      ),
    );
  }
  for (final p in onDay.supplierPayments) {
    final m = _up(p['payment_method']).isEmpty
        ? 'CASH'
        : _up(p['payment_method']);
    final sup = p['supplier_name'] as String?;
    entries.add(
      DayBookEntry(
        id: '${p['id'] ?? ''}',
        type: EntryType.expense,
        category: 'Supplier Payment',
        title: sup != null && sup.isNotEmpty
            ? 'Supplier — $sup'
            : 'Supplier Payment',
        note: p['purchase_id'] != null ? 'Order settlement' : 'On-account',
        method: methodKindFromString(m),
        methodLabel: m,
        amount: _amt(p),
        createdAt: _at(p['created_at'], selectedDate),
      ),
    );
  }
  entries.sort((a, b) => a.createdAt.compareTo(b.createdAt));

  // Running balance: the physical drawer only (web's movesCash).
  var running = openingBal;
  final withBal = <DayBookEntry>[];
  for (final e in entries) {
    final moves = e.type != EntryType.creditSale && e.methodLabel == 'CASH';
    if (moves) {
      running = e.type == EntryType.income
          ? running + e.amount
          : running - e.amount;
    }
    withBal.add(e.withRunning(running, noCash: !moves));
  }

  return DayBookLedger(
    fromCache: fromCache,
    unsyncedEntries: unsyncedEntries,
    date: selectedDate,
    openingBal: openingBal,
    carriedFrom: carried?.from,
    carriedCounted: carried?.counted ?? false,
    cashSales: flow.cashSales,
    bankSales: flow.bankSales,
    creditSales: flow.creditSales,
    cashCollect: flow.cashCollect,
    bankCollect: flow.bankCollect,
    cashIn: flow.cashIn,
    bankIn: flow.bankIn,
    totalExpenses: flow.totalExpenses,
    cashExpenses: flow.cashExpenses,
    bankExpenses: flow.bankExpenses,
    moneyExpenses: flow.cashExpenses + flow.bankExpenses,
    nonCashExpenses: flow.nonCashExpenses,
    advanceCashIn: flow.advanceCashIn,
    advanceCashOut: flow.advanceCashOut,
    advanceBankIn: flow.advanceBankIn,
    advanceBankOut: flow.advanceBankOut,
    cashPurchPaid: flow.cashPurchPaid,
    bankPurchPaid: flow.bankPurchPaid,
    cashSupPay: flow.cashSupPay,
    bankSupPay: flow.bankSupPay,
    totalPurchPaid: flow.totalPurchPaid,
    cashOut: flow.cashOut,
    bankOut: flow.bankOut,
    closingBal: closingBal,
    isLocked: record?.isClosed ?? false,
    closedAt: record?.closedAt,
    hasOpening: record != null,
    savedPhysicalCash: record?.physicalCash,
    savedVariance: record?.variance,
    // Web: Number(prevRecord?.closing_balance) || null.
    prevClosing: (prev == null || prev.closingBalance == 0)
        ? null
        : prev.closingBalance,
    entries: withBal,
  );
}

/// Amounts in a log note, as web prints them: plain numbers, no symbol.
class Money0 {
  static String f(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);
}
