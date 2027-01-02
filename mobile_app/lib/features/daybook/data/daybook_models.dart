import 'day_book_rules.dart';

enum MethodKind { cash, bank, credit, other }

MethodKind methodKindFromString(String? s) {
  final v = (s ?? '').toUpperCase();
  if (['BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS', 'CARD', 'CHEQUE'].contains(v)) return MethodKind.bank;
  if (v == 'CREDIT') return MethodKind.credit;
  if (v == 'CASH') return MethodKind.cash;
  return MethodKind.other;
}

class DayBookRecord {
  final String id;
  final String tenantId;
  final String date;
  final double openingBalance;
  final double closingBalance;
  final double totalSales;
  final double totalExpenses;
  final double? physicalCash;
  final double? variance;

  /// The late cash a closed day was closed with (20270316); null on other days.
  final double? lateCash;
  final bool isClosed;
  final DateTime? closedAt;

  /// Closed before 20270316 or by an older app: no total of the cash book was kept.
  /// False when the row does not say (this phone's copy has no such column).
  final bool closedWithoutTotal;

  DayBookRecord({
    required this.id, required this.tenantId, required this.date,
    required this.openingBalance, required this.closingBalance,
    required this.totalSales, required this.totalExpenses,
    this.physicalCash, this.variance, this.lateCash,
    required this.isClosed, this.closedAt, this.closedWithoutTotal = false,
  });

  /// A closed day's difference, by the web's rule (closedDayVerdict,
  /// shared/fixtures/day_book_closed.json). [bookNow]: the day's closing as the book
  /// reads now, null when it is not known.
  /// The difference is the one saved with the close, which the server posted: money that
  /// reached the day's book since is the next day's late cash, and is told there. On a day
  /// [closedWithoutTotal] no later day tells it, and sums of that time could be wrong
  /// (PR 428): its count is compared with the book as it reads now.
  ({double? difference, bool saved, double closing, double? closingWas}) closedVerdict(double? bookNow) {
    final counted = physicalCash, kept = variance == null ? null : addUp([variance!]);
    if (counted == null) return (difference: kept, saved: kept != null, closing: closingBalance, closingWas: null);
    final closing = bookNow != null && closedWithoutTotal ? bookNow : closingBalance;
    final difference = closing == closingBalance && kept != null ? kept : addUp([counted, -closing]);
    return (
      difference: difference,
      saved: difference == kept,
      closing: closing,
      closingWas: bookNow != null && closingBalance != bookNow ? closingBalance : null,
    );
  }

  factory DayBookRecord.fromMap(Map<String, dynamic> m) => DayBookRecord(
    id: m['id'] as String,
    tenantId: (m['tenant_id'] ?? '') as String,
    date: (m['date'] ?? '') as String,
    // A figure saved before sums were in whole paise reads as its paise value.
    openingBalance: addUp([(m['opening_balance'] as num?)?.toDouble() ?? 0]),
    closingBalance: addUp([(m['closing_balance'] as num?)?.toDouble() ?? 0]),
    totalSales: (m['total_sales'] as num?)?.toDouble() ?? 0,
    totalExpenses: (m['total_expenses'] as num?)?.toDouble() ?? 0,
    physicalCash: (m['physical_cash'] as num?)?.toDouble(),
    variance: (m['variance'] as num?)?.toDouble(),
    lateCash: (m['late_cash'] as num?)?.toDouble(),
    isClosed: (m['is_closed'] as bool?) ?? false,
    closedAt: m['closed_at'] != null ? DateTime.tryParse(m['closed_at'] as String) : null,
    closedWithoutTotal: m.containsKey('cash_book_total') && m['cash_book_total'] == null,
  );
}

enum EntryType { income, expense, creditSale, refund }

class DayBookEntry {
  final String id;
  final EntryType type;
  final String category;
  final String title;
  final String? note;
  final MethodKind method;
  final String methodLabel;
  final double amount;
  final DateTime createdAt;
  double runningBalance;
  /// The line belongs to a voided bill: shown as "Voided". A label only.
  final bool voided;

  DayBookEntry({
    required this.id, required this.type, required this.category,
    required this.title, this.note, required this.method,
    required this.methodLabel, required this.amount,
    required this.createdAt, this.runningBalance = 0, this.voided = false,
  });
}

/// The cash carried into a day nobody opened (the web's carriedOpening,
/// src/lib/dayBook.js): the last CLOSED day's count, or its closing when nobody
/// counted, plus what every day since put into the drawer and took out of it.
class CarriedOpening {
  final double opening;

  /// The closed day it starts from, and whether that day's cash was counted.
  final String from;
  final bool counted;

  /// The days since changed the figure.
  final bool moved;
  const CarriedOpening({required this.opening, required this.from, required this.counted, required this.moved});
}

class DayBookLedger {
  final String date;
  final double openingBal;

  /// What reached the cash book for days already closed (20270316), beside the
  /// opening and never in it; 0 when there is none or the server cannot tell.
  /// [lastClosed] is the last closed day, read only when there is some.
  final double lateCash;
  final DayBookRecord? lastClosed;

  /// The server did not say what came late, so the closing may lack it: no over or
  /// short, no count saved and no close. Not set when the day is the saved copy.
  final bool lateUnread;
  final double cashSales;
  final double bankSales;
  final double creditSales;
  final double cashCollect;
  final double bankCollect;
  final double cashIn;
  final double bankIn;
  final double totalExpenses;
  final double cashPurchPaid;
  final double bankPurchPaid;
  /// Money paid to suppliers, part of [totalPurchPaid].
  final double cashSupPay;
  final double bankSupPay;
  final double totalPurchPaid;
  final double cashOut;

  /// Money paid back to clients that day (client_refunds): cash ones are in
  /// [cashOut]; UPI and bank ones are shown but not counted against the
  /// drawer. [refundsRead] is false when they could not be read (offline).
  final double cashRefunds;
  final double bankRefunds;
  final bool refundsRead;

  /// Later collections taken back off a bill that day (20270230): cash ones
  /// are in [cashOut]; UPI and bank ones are shown but not from the drawer.
  final double cashReversed;
  final double bankReversed;

  /// What else moved the drawer (otherCashRows): in is in [cashIn], out in
  /// [cashOut]. The entries themselves, by name, are [otherIn] and [otherOut].
  final double otherCashIn;
  final double otherCashOut;
  final List<DayBookEntry> otherIn;
  final List<DayBookEntry> otherOut;
  final double closingBal;
  final bool isLocked;
  final DateTime? closedAt;
  final bool hasOpening;
  final double? savedPhysicalCash;
  final double? savedVariance;

  /// A closed day's row; [closingBal] is the book as it reads now.
  final DayBookRecord? closedRow;

  /// What a day nobody opened starts with; null when no day before it was
  /// closed, or it could not be worked out.
  final CarriedOpening? carried;

  /// Why none is offered when entries of the days before are still on this
  /// phone only: which, in words ("1 purchase").
  final String? carriedWaits;

  /// They can be waiting for a bill this phone holds back: Send now helps, not
  /// the internet.
  final bool carriedHeld;
  final List<DayBookEntry> entries;

  /// True when the figures came from the local cache because the server could
  /// not be reached. A cached day is only as complete as the last sync, so an
  /// empty ledger means "nothing was cached for this date" — which is NOT the
  /// same as "no trade happened". The screen has to say which, or a cashier
  /// reads a blank day as a closed till.
  final bool fromCache;

  /// Sales / collections in these figures that were rung on this phone and
  /// have not reached the server yet. They are included (it is the cashier's
  /// drawer), but the screen says how many so nobody mistakes them for books.
  final int unsyncedEntries;

  /// What `day_book_stamp` said when this day was read, sent with a close: the
  /// server refuses one whose figures changed since. Null when it did not answer.
  final String? stamp;

  /// True when this day's own day_book row could not be read: it may already
  /// be open or closed, so neither is offered and no opening is shown.
  final bool dayUnknown;

  DayBookLedger({
    required this.date,
    required this.openingBal,
    this.lateCash = 0, this.lastClosed, this.lateUnread = false,
    this.cashSales = 0, this.bankSales = 0, this.creditSales = 0,
    this.cashCollect = 0, this.bankCollect = 0,
    this.cashIn = 0, this.bankIn = 0,
    this.totalExpenses = 0, this.cashPurchPaid = 0, this.bankPurchPaid = 0,
    this.cashSupPay = 0, this.bankSupPay = 0,
    this.totalPurchPaid = 0, this.cashOut = 0,
    this.cashRefunds = 0, this.bankRefunds = 0, this.refundsRead = true,
    this.cashReversed = 0, this.bankReversed = 0,
    this.otherCashIn = 0, this.otherCashOut = 0,
    this.otherIn = const [], this.otherOut = const [],
    required this.closingBal,
    required this.isLocked,
    this.closedAt,
    required this.hasOpening,
    this.savedPhysicalCash,
    this.savedVariance,
    this.closedRow,
    this.carried,
    this.carriedWaits,
    this.carriedHeld = false,
    this.entries = const [],
    this.fromCache = false,
    this.unsyncedEntries = 0,
    this.stamp,
    this.dayUnknown = false,
  });

  /// The book as it reads now, for a closed day's row; null when it was not read in full.
  double? get bookNow => fromCache || lateUnread ? null : closingBal;

  int get txCount => entries.length;
  bool get isDeficit => closingBal < 0;
  double get totalCashReceipts => cashSales + cashCollect;
  double get totalBankReceipts => bankSales + bankCollect;
}
