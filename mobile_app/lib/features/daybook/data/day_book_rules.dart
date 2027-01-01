// What a day's sales put in the drawer. Port of the web's rules
// (src/lib/dayBook.js: saleReceiptsByMode, BANK_METHODS).
//
// A sale is dated when the BILL was raised. Money for it can arrive later:
// before server 20270104 as a raise of the bill's paidAmount (posted to the
// cash book as a "Collection on sale" row on the day it came), after it as a
// client receipt (client_payments, its own row, on its own day). Counting the
// bill's total on its own day as well counted that money twice, on two days.
//
// The cash book (account_transactions, ref_type SALE) has one row per money
// event with its own date, and since 20270104 it holds a bill's own money
// only. So, as on the web, the day's sale money is read from it. Receipts
// keep coming from client_payments, as before.

import 'package:mobile_app/core/utils/money.dart';

const dayBookBankMethods = ['BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS', 'CARD', 'CHEQUE'];

bool isBankMethod(String? m) =>
    dayBookBankMethods.contains((m ?? '').toUpperCase());

double _num(dynamic v) =>
    v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;

/// Rupee amounts added in whole paise (the web's addUp, dayBook.js). Added as
/// they are, 0.3 - 0.1 - 0.2 lands a hair below 0, and a day that ends on 0
/// becomes a deficit.
double addUp(Iterable<double> rupees) =>
    rupees.fold(0.0, (t, v) => t + (v * 100).roundToDouble()) / 100;

/// An amount as the Day Book shows it: whole rupees when it is, else with its
/// paise, so that 40 paise over never reads as zero.
String dayBookMoney(double v) =>
    (v * 100).round() % 100 == 0 ? Money.inr(v) : Money.inrExact(v);

/// One cash-book row's signed amount: OUT on a sale is a reversal.
double signedLedgerAmount(Map<String, dynamic> r) =>
    (r['direction'] ?? 'IN').toString().toUpperCase() == 'OUT'
        ? -_num(r['amount'])
        : _num(r['amount']);

/// A reversing row written by reverse_sale_collection (20270230): an OUT on a
/// sale with the note 'Collection reversed'. Read by the note (the web does
/// the same), so it works before the reverses_id column is on a server.
bool isCollectionReversal(Map<String, dynamic> r) =>
    (r['direction'] ?? '').toString().toUpperCase() == 'OUT' &&
    (r['note'] ?? '').toString().trim() == 'Collection reversed';

/// Money collected later on a bill (settle_sale_payment): an IN sale row
/// with a note starting 'Collection' (not the reversal).
bool isLaterCollection(Map<String, dynamic> r) =>
    (r['direction'] ?? 'IN').toString().toUpperCase() != 'OUT' &&
    (r['note'] ?? '').toString().startsWith('Collection');

/// Sale money that reached the drawer on the day, by where it landed. Pass
/// only ref_type SALE rows. An unknown mode is left out of both.
///
/// A later collection taken back (20270230) is NOT netted into sales: it is
/// money out on the day it was reversed, its own line ([cashReversed],
/// [bankReversed]). Any other OUT on a sale still nets, as before.
({double cash, double bank, double cashReversed, double bankReversed})
    saleReceiptsByMode(List<Map<String, dynamic>> rows) {
  var cash = 0.0, bank = 0.0, cashRev = 0.0, bankRev = 0.0;
  for (final r in rows) {
    final mode = (r['mode'] ?? 'CASH').toString().toUpperCase();
    if (isCollectionReversal(r)) {
      if (mode == 'CASH') {
        cashRev = addUp([cashRev, _num(r['amount'])]);
      } else if (isBankMethod(mode)) {
        bankRev = addUp([bankRev, _num(r['amount'])]);
      }
      continue;
    }
    final v = signedLedgerAmount(r);
    if (mode == 'CASH') {
      cash = addUp([cash, v]);
    } else if (isBankMethod(mode)) {
      bank = addUp([bank, v]);
    }
  }
  return (cash: cash, bank: bank, cashReversed: cashRev, bankReversed: bankRev);
}

/// What a purchase's cash-book row (ref_type PURCHASE) says was paid at the
/// counter: OUT is paid, an IN gives it back. On a credit purchase it is the
/// part paid now. Money paid to the supplier later is not in it: that is a
/// supplier payment, with its own row.
double purchaseRowPaid(Map<String, dynamic> r) =>
    (r['direction'] ?? 'OUT').toString().toUpperCase() == 'IN' ? -_num(r['amount']) : _num(r['amount']);

/// A voided bill. void_sale leaves the row (deleted_at empty) with its
/// statuses VOIDED, so a read that filters only deleted_at still returns it.
/// voided_at decides too: a late write can put paymentStatus back to PENDING.
bool isVoidedBill(Map<String, dynamic> s) =>
    (s['voided_at'] ?? '').toString().isNotEmpty ||
    (s['status'] ?? '').toString().toUpperCase() == 'VOIDED' ||
    (s['paymentStatus'] ?? '').toString().toUpperCase() == 'VOIDED';

/// The same as a filter for the server.
const voidedBillFilter = 'voided_at.not.is.null,status.eq.VOIDED,paymentStatus.eq.VOIDED';

/// A bill read from this phone's queue: not sent, or sent and not read back.
bool isQueuedBill(Map<String, dynamic> s) => const ['pending', 'synced'].contains(s['_sync']);

/// Money taken on queued CREDIT bills of a client, as the client payments
/// process_sale makes of it (CASH, its id is CP- and the bill's). Not a walk-in's: the
/// server puts that in no cash book ([walkInCreditCounterMoney]).
List<Map<String, dynamic>> queuedCreditPayments(List<Map<String, dynamic>> sales) => [
      for (final s in sales)
        if (isQueuedBill(s) &&
            (s['paymentMethod'] ?? '').toString().toUpperCase() == 'CREDIT' &&
            !const ['', 'WALKIN'].contains((s['shopId'] ?? '').toString().toUpperCase()) &&
            offlineSaleTakings(s) > 0)
          {
            'id': 'CP-${s['id']}',
            'amount': offlineSaleTakings(s),
            'payment_method': 'CASH',
            'notes': s['_sync'] == 'pending' ? 'Not synced yet' : null,
            'client_id': s['shopId'],
            'created_at': s['created_at'],
          },
    ];

/// When the cash book could not be read (offline): what a non-credit bill
/// put in the drawer, from the bill alone. The old rule (its whole total),
/// less whatever receipts put on it, which the receipts' own day counts.
///
/// A bill of this phone's own queue ('_sync') carries what was taken for it:
/// that, up to the total, as process_sale records it (Sale._statusShown).
double offlineSaleTakings(Map<String, dynamic> s) {
  if (isVoidedBill(s)) return 0;
  final total = _num(s['totalAmount']);
  if (isQueuedBill(s)) return addUp([_num(s['paidAmount']).clamp(0, total).toDouble()]);
  final receipt = _num(s['receipt_paid']);
  if (receipt <= 0) return total;
  final own = addUp([_num(s['paidAmount']), -receipt]);
  return own <= 0 ? 0 : (own > total ? total : own);
}

/// Money taken at the counter on a CREDIT bill of NO client, as the web reads
/// it (dayBook.js receivedOnDay): the bill's paidAmount (capped at the total),
/// unless the bill was written to on a later day (a settlement, counted on its
/// own day). 0 for a client's bill (its counter money is a client payment).
double walkInCreditCounterMoney(Map<String, dynamic> s) {
  if (isVoidedBill(s)) return 0;
  if ((s['paymentMethod'] ?? '').toString().toUpperCase() != 'CREDIT') return 0;
  final shop = (s['shopId'] ?? (s['customerInfo'] is Map ? (s['customerInfo'] as Map)['id'] : null))
      ?.toString();
  if (shop != null && shop.isNotEmpty && shop.toUpperCase() != 'WALKIN') return 0;
  final d = (s['date'] ?? '').toString();
  final u = (s['updated_at'] ?? '').toString();
  if (d.length >= 10 && u.length >= 10 && u.substring(0, 10).compareTo(d.substring(0, 10)) > 0) return 0;
  final total = _num(s['totalAmount']);
  final paid = _num(s['paidAmount']);
  return paid <= 0 ? 0 : (paid > total ? total : paid);
}

/// Cash-book rows of the drawer that no other list of the Day Book holds.
const otherCashKinds = ['TRANSFER', 'LOAN_EMI', 'MANUAL', 'STAFF_ADVANCE'];

/// The drawer's account, the one save_day_book posts to; null in a shop with
/// no cash account. Pass the accounts that are not deleted.
String? cashAccountId(List<Map<String, dynamic>> accounts) {
  final cash = [
    for (final a in accounts)
      if ('${a['type'] ?? ''}'.toUpperCase() == 'CASH') a
  ];
  int rank(Map<String, dynamic> a) => a['is_default'] == true ? 0 : 1;
  int at(Map<String, dynamic> a) => DateTime.tryParse('${a['created_at'] ?? ''}')?.microsecondsSinceEpoch ?? 0;
  cash.sort((a, b) => rank(a) != rank(b) ? rank(a) - rank(b) : at(a).compareTo(at(b)));
  return cash.isEmpty ? null : '${cash.first['id']}';
}

/// The rows that moved the drawer outside the Day Book's own lists (the web's
/// otherCashRows, src/lib/dayBook.js): transfers, loan payments, entries by
/// hand, staff advances. The account says it, not the mode: a transfer and an
/// entry by hand have none, and a loan payment says BANK whatever account it
/// was paid from. Only a staff advance says how it was paid. Sales, payments,
/// purchases, expenses and refunds have their own list, and the difference of
/// a day close (DAY_CLOSE_VARIANCE) is in the count already.
List<Map<String, dynamic>> otherCashRows(
    List<Map<String, dynamic>> rows, List<Map<String, dynamic>> accounts) {
  final drawer = cashAccountId(accounts);
  if (drawer == null) return const [];
  final names = {for (final a in accounts) a['id']: a['name']};
  return [
    for (final r in rows)
      if (r['account_id'] == drawer &&
          otherCashKinds.contains(r['ref_type']) &&
          !(r['ref_type'] == 'STAFF_ADVANCE' && isBankMethod(r['mode'] as String?)))
        {...r, 'other_account': names[r['counter_account_id']]},
  ];
}

bool isCashIn(Map<String, dynamic> r) => '${r['direction'] ?? ''}'.toUpperCase() == 'IN';

/// What an "other cash" row is called (the web's otherCashName).
({String title, String? note}) otherCashName(Map<String, dynamic> r) {
  final into = isCashIn(r);
  final note = '${r['note'] ?? ''}'.trim();
  final other = r['other_account'];
  switch (r['ref_type']) {
    case 'TRANSFER':
      return (
        title: other != null ? 'Transfer ${into ? 'from' : 'to'} $other' : 'Transfer ${into ? 'in' : 'out'}',
        note: const ['', 'Transfer in', 'Transfer out'].contains(note) ? null : note,
      );
    case 'LOAN_EMI':
      return (title: note.isEmpty ? 'Loan payment' : note, note: null);
    case 'STAFF_ADVANCE':
      return (title: note.isNotEmpty ? note : into ? 'Staff advance paid back' : 'Staff advance', note: null);
  }
  return note.isEmpty ? (title: 'Entry by hand', note: null) : (title: note, note: 'Entry by hand');
}

/// The interest of a loan payment, booked as an expense. It is inside the
/// payment, whose cash-book row holds the full amount, so it is no money out of
/// its own. An older payment's interest says BANK or CASH: that one has a
/// cash-book row and did leave an account, as any expense.
bool isLoanInterest(Map<String, dynamic> e) => '${e['payment_method'] ?? ''}'.toUpperCase() == 'LOAN_EMI';
