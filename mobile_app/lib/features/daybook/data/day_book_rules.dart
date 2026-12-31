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
