// Cash return and refund on the phone: the words and the small sums the
// screens show. Kept free of Flutter so it can be tested on its own.
//
// The money rule itself lives on the server (20270188 _client_refund_insert):
// the most that can go back is client_refund_limit, which the phone only
// DISPLAYS. Everything here is derived from three figures the screen already
// has: the return's value, the server's limit and the amount typed.
//
//   cleared  = value - limit   what the return takes off what they owe first
//   paid     = amount          what leaves the drawer now
//   credit   = limit - amount  what stays on their account
//
// Approved boards: mockups/cash-refund/cash-refund.html, Phone 1 to 10.

import 'package:mobile_app/core/database/sync_errors.dart'
    show isReturnBillMissing, kBillStillSavingText;
import 'package:mobile_app/core/sync/money_actions.dart'
    show isMissingFunction, isUnclearFailure, refusalCode, serverReason, writeFailureText;
import 'package:mobile_app/core/utils/money.dart';

/// How money is paid back. Cash, UPI and Bank only (no cheque, no card).
enum RefundMethod { cash, upi, bank }

extension RefundMethodText on RefundMethod {
  /// The value the server takes (p_method / p_refund_method).
  String get wire => switch (this) {
        RefundMethod.cash => 'CASH',
        RefundMethod.upi => 'UPI',
        RefundMethod.bank => 'BANK',
      };

  /// The segment label.
  String get label => switch (this) {
        RefundMethod.cash => 'Cash',
        RefundMethod.upi => 'UPI',
        RefundMethod.bank => 'Bank',
      };

  /// "Paid back in cash", "Paid back by UPI", "Paid back by bank".
  String get phrase => switch (this) {
        RefundMethod.cash => 'in cash',
        RefundMethod.upi => 'by UPI',
        RefundMethod.bank => 'by bank',
      };
}

RefundMethod refundMethodFromWire(String? s) => switch ((s ?? '').toUpperCase()) {
      'UPI' => RefundMethod.upi,
      'BANK' => RefundMethod.bank,
      _ => RefundMethod.cash,
    };

/// Phone 7: a walk-in's "Paid with" starts on how the bill was paid, the
/// same rule as the web form: UPI by UPI, a bank transfer by bank, anything
/// else (card and cheque included) on Cash.
RefundMethod walkInStartMethod(String? billMethod) =>
    switch ((billMethod ?? '').toUpperCase()) {
      'UPI' => RefundMethod.upi,
      'BANK' || 'TRANSFER' || 'NEFT' || 'RTGS' => RefundMethod.bank,
      _ => RefundMethod.cash,
    };

/// After a return: what to say when the server's value for it is not the
/// form's; null when they agree. The server works the value out itself.
/// [booked] null: it could not be read back.
String? returnValueNote({required double shown, required double? booked}) => booked == null
    ? 'Its value could not be read back: check it in Returns.'
    : (booked - shown).abs() < 0.005
        ? null
        : 'Booked at ${rupees(booked)}, not the ${rupees(shown)} on the form.';

/// Rupees: whole when whole (₹860), to the paisa when not (₹659.50).
String rupees(num v) {
  final r = (v * 100).roundToDouble() / 100;
  return r == r.roundToDouble() ? Money.inr(r) : Money.inrExact(r);
}

/// What the person typed, as an amount: commas and spaces ignored, two
/// places at most. Null when nothing (or nothing readable) is typed.
double? parseRefundAmount(String text) {
  final t = text.replaceAll(',', '').replaceAll(' ', '').replaceAll('₹', '');
  if (t.isEmpty) return null;
  final v = double.tryParse(t);
  if (v == null || v.isNaN || v.isInfinite) return null;
  return (v * 100).roundToDouble() / 100;
}

/// The amount field as it starts: "860", or "659.5" kept to two places.
String amountText(double v) {
  final r = (v * 100).roundToDouble() / 100;
  return r == r.roundToDouble() ? r.toStringAsFixed(0) : r.toStringAsFixed(2);
}

const _eps = 0.004;

enum AmountCheck { ok, empty, zero, over }

/// The phone's own check of a typed amount against the server's limit, so
/// the slide can stay off and say why. The server checks again.
AmountCheck checkRefundAmount(double? amount, double limit) {
  if (amount == null) return AmountCheck.empty;
  if (amount <= _eps) return AmountCheck.zero;
  if (amount > limit + _eps) return AmountCheck.over;
  return AmountCheck.ok;
}

/// Phone 8 and the pay-back sheet: the inline line when over the most.
String overLimitText(double limit, {bool held = false}) => held
    ? 'Only ${rupees(limit)} is held'
    : 'Only ${rupees(limit)} can go back. Lower the amount.';

/// The slide's words.
String returnSlideLabel({
  required double units,
  required bool payBack,
  double? amount,
  AmountCheck check = AmountCheck.ok,
}) {
  if (units <= 0) return 'Pick what is coming back';
  if (payBack) {
    return switch (check) {
      AmountCheck.over => 'Lower the amount to go on',
      AmountCheck.empty || AmountCheck.zero => 'Enter the amount to go on',
      AmountCheck.ok => 'Slide to return and pay ${rupees(amount ?? 0)}',
    };
  }
  final u = units == units.roundToDouble()
      ? units.toStringAsFixed(0)
      : '$units';
  return 'Slide to return $u ${units == 1 ? 'unit' : 'units'}';
}

/// What a return of [value] does when the most that can go back is [limit].
class SettlePlan {
  final double value;
  final double limit;
  const SettlePlan({required this.value, required this.limit});

  /// Taken off what they owe before any money can go back.
  double get cleared {
    final c = value - limit;
    return c > _eps ? c : 0;
  }

  /// Phone 3: nothing can go back, the return only lowers what they owe.
  bool get onlyLowersDebt => limit <= _eps && value > _eps;
}

enum BreakdownKind { clears, paidBack, staysCredit }

typedef BreakdownLine = ({BreakdownKind kind, String label, double amount});

/// Phone 2 and Phone 6: the short breakdown under the amount. Shown only when
/// part of the return first clears what they owe ([SettlePlan.cleared] > 0);
/// empty otherwise, and empty for an amount the slide would refuse.
List<BreakdownLine> refundBreakdown({
  required SettlePlan plan,
  required double? amount,
  required RefundMethod method,
  String? owedBill,
}) {
  if (plan.cleared <= 0) return const [];
  if (checkRefundAmount(amount, plan.limit) != AmountCheck.ok) return const [];
  final a = amount!;
  final rest = plan.limit - a;
  return [
    (
      kind: BreakdownKind.clears,
      label: owedBill == null
          ? 'First clears what they owe'
          : 'First clears what they owe on $owedBill',
      amount: plan.cleared,
    ),
    (kind: BreakdownKind.paidBack, label: 'Paid back now ${method.phrase}', amount: a),
    if (rest > _eps)
      (kind: BreakdownKind.staysCredit, label: 'Stays as credit on their account', amount: rest),
  ];
}

/// Where the client's other debt sits, for the card words (display only:
/// the server's limit already counts every bill).
enum OwedWhere { nowhere, thisBill, otherBill, unknown }

/// Phone 1 / 2 / 6: the "Give money back now" card's line.
String moneyBackSubtitle(SettlePlan p,
    {OwedWhere where = OwedWhere.unknown, String? otherBill}) {
  if (p.cleared <= 0) {
    return 'They paid for this bill, so up to ${rupees(p.limit)} can go back';
  }
  if (where == OwedWhere.otherBill && otherBill != null) {
    return 'They still owe ${rupees(p.cleared)} on $otherBill, so up to '
        '${rupees(p.limit)} can go back';
  }
  return '${rupees(p.cleared)} comes off what they owe, up to '
      '${rupees(p.limit)} can go back';
}

/// Phone 1 / 2 / 6: the "Keep as credit on their account" card's line.
String keepCreditSubtitle(SettlePlan p, {OwedWhere where = OwedWhere.unknown}) {
  if (p.cleared <= 0 || where == OwedWhere.otherBill) {
    return 'Used against their next bill';
  }
  return '${rupees(p.cleared)} comes off what they owe, ${rupees(p.limit)} '
      'stays as credit';
}

/// Phone 1: the note under the amount when nothing clears a debt.
String amountNote({required double limit, required double amount}) {
  final rest = limit - amount;
  if (rest <= _eps) {
    return 'Nothing stays as credit. Lower the amount to give back part of it.';
  }
  return '${rupees(rest)} stays as credit on their account.';
}

/// A balance as the boards say it: owed (+) or advance (-).
///   "Settled · ₹0", "Still in advance · ₹500", "Owes ₹200".
String accountAfterText(double balance) {
  if (balance < -0.5) return 'Still in advance · ${rupees(-balance)}';
  if (balance > 0.5) return 'Owes ${rupees(balance)}';
  return 'Settled · ₹0';
}

/// Phone 5 done screen: "Settled · ₹0", "₹160 in advance", "Owes ₹200".
String leftOnAccountText(double balance) {
  if (balance < -0.5) return '${rupees(-balance)} in advance';
  if (balance > 0.5) return 'Owes ${rupees(balance)}';
  return 'Settled · ₹0';
}

// ── Offline and permission lines ─────────────────────────────────────────

/// Offline: the money-back card is not offered, and says why. A refund is
/// never put in the offline send queue.
const kRefundNeedsInternet =
    'Giving money back needs the internet. Keep it as credit, or connect and '
    'try again.';

const kPayBackNeedsInternet =
    'Paying back credit needs the internet. Connect and try again.';

/// A walk-in return pays back at once, so it needs the internet like every
/// return.
const kWalkInNeedsInternet =
    'A return needs the internet. Connect, then slide to return and pay.';

/// can_refund() said no (the server's own words, 20270188).
const kRefundNotAllowed =
    'Only the owner, or a login allowed to edit Sales, can pay money back.';

/// The server has no refund functions yet (an older server).
const kRefundNotOnServer =
    'Paying money back is not ready on the server yet. Keep it as credit for now.';

/// Phone 9: the quiet line under the refund menu.
const kRefundLocked =
    'A refund cannot be changed. To fix one, delete it and enter it again.';
const kRefundOwnerOnly =
    'Only the owner can delete a refund. Ask them if this one is wrong.';

// ── Failures ─────────────────────────────────────────────────────────────

/// The refusal codes the refund functions send in HINT (20270188, 20270189).
const kRefundHints = {
  'REFUND_OVER_CREDIT',
  'REFUND_OVER_RETURN',
  'WALKIN_REFUND_IS_FULL',
  'WALKIN_NEEDS_RETURN',
  'REFUND_METHOD',
  'REFUND_AMOUNT',
  'REFUND_ACCOUNT',
  'REFUND_NOT_ALLOWED',
  'REFUND_DELETE_OWNER_ONLY',
  'REFUND_NOT_FOUND',
  'REFUND_CLIENT_NOT_FOUND',
  'REFUND_CLIENT_MISMATCH',
  'RETURN_NOT_FOUND',
  'RETURN_HAS_REFUND',
  'REFUND_NO_ID',
};

/// Refusals shown as the red line under the amount, in the server's words
/// (the web does the same).
const kRefundInlineHints = {'REFUND_OVER_CREDIT', 'REFUND_OVER_RETURN'};

/// Refusals the person fixes by changing the amount (the screen re-reads the
/// limit, because the balance moved since it was read).
const kRefundAmountHints = {
  'REFUND_OVER_CREDIT',
  'REFUND_OVER_RETURN',
  'WALKIN_REFUND_IS_FULL',
  'REFUND_AMOUNT',
};

enum RefundFailure { refused, unclear, notSent, notOnServer }

/// Which kind of failure [e] is, for the screen's next step.
RefundFailure refundFailureKind(Object e) {
  if (e is String) return RefundFailure.notSent;
  if (isMissingFunction(e)) return RefundFailure.notOnServer;
  if (isUnclearFailure(e)) return RefundFailure.unclear;
  if (refusalCode(e) != null) return RefundFailure.refused;
  final text = writeFailureText(e);
  return text.startsWith('Could not reach the server') ||
          text.startsWith('Sign in again')
      ? RefundFailure.notSent
      : RefundFailure.refused;
}

/// What the person is told. Refused: the server's own sentence (every refund
/// refusal carries a plain message and a HINT code). Unclear: "May have gone
/// through", never "Not saved". [where] names the place to check.
String refundFailureText(Object e, {required String where}) {
  if (refundFailureKind(e) == RefundFailure.notOnServer) {
    return kRefundNotOnServer;
  }
  return writeFailureText(e, where: where);
}

/// process_sales_return refused a line returned more than it was sold
/// (20270191). The server's sentence names the item and what is left.
const kReturnQtyHint = 'RETURN_QTY_EXCEEDS_SOLD';

/// process_sales_return refused a Delivery bill that has not been dispatched
/// (20270193: sales.fulfillment_status 'PENDING_DISPATCH', ERRCODE 23514).
/// Checked before anything is written.
const kReturnBeforeDispatchHint = 'RETURN_BEFORE_DISPATCH';

/// The bill's sales.fulfillment_status that the server refuses a return on.
const kPendingDispatch = 'PENDING_DISPATCH';

/// True for a Delivery bill (made on the web) not dispatched yet: no return
/// can be made on it. Null / any other status: a return is offered as before
/// (the server's refusal is the backstop when the phone could not tell).
bool isPendingDispatch(String? fulfillmentStatus) =>
    (fulfillmentStatus ?? '').trim().toUpperCase() == kPendingDispatch;

/// Why the bill screen does not offer "Process return" on such a bill. The
/// phone has no dispatch action, so it points at the computer.
const kReturnBeforeDispatchText =
    'Not dispatched yet. Dispatch it on the computer first, then a return can be made.';

/// Definite refusals of a return: the server wrote nothing, so the screen
/// says so and stays open (no "Check again").
const kReturnRefusedHints = {kReturnQtyHint, kReturnBeforeDispatchHint};

/// What the return screen says when process_sales_return fails. The bill
/// still being saved and the definite refusals in [kReturnRefusedHints] get
/// their own words; everything else is [refundFailureText] (a transport
/// failure stays "May have gone through", never "Not saved").
String returnFailureText(Object e, {String where = 'Returns'}) {
  // The bill is not on the server yet (a sale queued on this phone).
  if (isReturnBillMissing(e)) return kBillStillSavingText;
  // A definite refusal: the server wrote nothing.
  if (kReturnRefusedHints.contains(refusalCode(e))) {
    return '${serverReason(e)} Nothing was saved.';
  }
  return refundFailureText(e, where: where);
}
