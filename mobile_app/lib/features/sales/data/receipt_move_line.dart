// The plain line after a bill edit that moved client receipt money
// (server 20270233). Port of the web's src/pages/sales/lib/receiptMoveLine.js:
// keep the two in step.
//
// edit_sale answers with the receipt money on the bill before and after the
// edit and where the difference went: other bills of the client (moved_to,
// by id) and the client's advance (advance_change). The phone does not edit
// bills through edit_sale yet; this is the wording for when it does.

import '../../../core/utils/money.dart';

double _num(dynamic v) {
  final n = v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;
  return (n * 100).roundToDouble() / 100;
}

String billLabel(String saleId) => 'Bill #${saleId.split('-').last}';

/// Null when nothing moved off the bill (or no answer: older servers).
String? receiptMoveLine(Map<String, dynamic>? answer, {String? clientName}) {
  if (answer == null) return null;
  final moved = _num(answer['receipt_moved']);
  if (!(moved > 0)) return null;
  final to = <({String id, double amount})>[
    for (final m in (answer['moved_to'] as List?) ?? const [])
      if (m is Map && m['sale_id'] != null && _num(m['amount']) > 0)
        (id: m['sale_id'].toString(), amount: _num(m['amount'])),
  ];
  final adv = _num(answer['advance_change']);
  final name = (clientName ?? '').trim();
  final who = name.isEmpty ? "the client's" : "$name's";
  final parts = [
    for (final m in to) '${Money.inr(m.amount)} went to ${billLabel(m.id)}',
    if (adv > 0) '${Money.inr(adv)} is now $who advance',
  ];
  final head = '${Money.inr(moved)} of client receipt money no longer fits this bill';
  if (parts.isEmpty) return '$head.';
  if (parts.length == 1) {
    final only = to.length == 1 && adv <= 0
        ? 'it went to ${billLabel(to.first.id)}'
        : 'it is now $who advance';
    return '$head: $only.';
  }
  final last = parts.removeLast();
  return '$head: ${parts.join(', ')} and $last.';
}

/// The cashier's line when the edit cut the bill's own (till) money:
/// "₹50 goes back to the customer." From edit_sale's own_reduced; null when
/// nothing was cut or the server did not say. Port of ownReducedLine (web).
String? ownReducedLine(Map<String, dynamic>? answer) {
  if (answer == null) return null;
  final cut = _num(answer['own_reduced']);
  return cut > 0 ? '${Money.inr(cut)} goes back to the customer.' : null;
}

/// The line when the client's receipt money filled the bill past the typed
/// paid (edit_sale's receipt_filled). Port of receiptFilledLine (web).
String? receiptFilledLine(Map<String, dynamic>? answer, {String? clientName}) {
  if (answer == null) return null;
  final filled = _num(answer['receipt_filled']);
  if (!(filled > 0)) return null;
  final name = (clientName ?? '').trim();
  final who = name.isEmpty ? "the client's" : "$name's";
  return '${Money.inr(filled)} of $who receipt money was put on this bill.';
}
