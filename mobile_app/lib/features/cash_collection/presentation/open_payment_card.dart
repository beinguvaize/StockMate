// The card for a payment the server has not answered yet, and the question that
// goes with it. The existing outcome card, with two choices; none is preselected.

import 'package:flutter/material.dart';
import 'package:mobile_app/core/errors/bl_error_card.dart';
import 'package:mobile_app/core/errors/error_capture.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/errors/error_report.dart';
import 'package:mobile_app/core/supabase/client.dart' show supabase;
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';

enum OpenPaymentChoice { same, another }

/// One reference per open payment while the app runs: what failed, as logged.
final _reports = <String, ErrorReport>{};

void rememberOpenReport(String paymentId, ErrorReport report) =>
    _reports[paymentId] = report;

/// The report the card shows. After the app was started again there is none, so
/// it is logged once more: the reference on the card is always in the log.
Future<ErrorReport> openPaymentReport(PendingBillPayment p, {required String screen}) async =>
    _reports[p.id] ??= await captureError(
        'a payment sent earlier has no answer yet', null,
        screen: screen,
        action: 'Record payment',
        tenantId: p.tenantId,
        userId: supabase.auth.currentUser?.id,
        result: ErrorResult(errorCodeInfo('NET-02'), outcome: ErrorOutcome.mayHaveSaved));

String openPaymentText(PendingBillPayment p, String clientName, {int open = 1}) {
  final method = p.method.isEmpty
      ? ''
      : ' ${p.method == 'UPI' ? 'UPI' : p.method[0] + p.method.substring(1).toLowerCase()}';
  return [
    '${Money.inrExact(p.amount)}$method from $clientName, recorded on ${formatIst(p.savedAt)}: '
        'the reply did not come back, so it may already be in the books.',
    if (open > 1) '$open payments of $clientName have no answer yet; this is one of them.',
    "Look at $clientName's payments, then say which it is. "
        'The same payment is sent again with its own number and date and is counted once.',
  ].join(' ');
}

List<BlErrorAction> openPaymentActions(void Function(OpenPaymentChoice)? pick) => [
      BlErrorAction('Same payment',
          key: const Key('open-payment-same'),
          onTap: pick == null ? null : () => pick(OpenPaymentChoice.same)),
      BlErrorAction('Another payment',
          key: const Key('open-payment-another'),
          onTap: pick == null ? null : () => pick(OpenPaymentChoice.another)),
    ];

/// Asks before anything is sent. Null when the card was closed without an answer.
Future<OpenPaymentChoice?> askAboutOpenPayment(BuildContext context, PendingBillPayment p,
    {required String clientName, required int open, required String screen}) async {
  final report = await openPaymentReport(p, screen: screen);
  if (!context.mounted) return null;
  OpenPaymentChoice? choice;
  await showErrorCardDialog(context,
      report: report,
      message: openPaymentText(p, clientName, open: open),
      actions: openPaymentActions((c) => choice = c));
  return choice;
}

/// "Already recorded", on a card that stays until it is closed.
Future<void> showAlreadyRecorded(BuildContext context, PendingBillPayment p,
    {required String clientName, required String text, required String screen}) async {
  final report = await captureError('the earlier try had reached the server', null,
      screen: screen,
      action: 'Record payment',
      tenantId: p.tenantId,
      userId: supabase.auth.currentUser?.id,
      result: ErrorResult(errorCodeInfo('DB-01'), outcome: ErrorOutcome.noChange));
  if (!context.mounted) return;
  await showErrorCardDialog(context,
      report: report,
      message: '${Money.inrExact(p.amount)} from $clientName, ${formatIst(p.savedAt)}. $text');
}
