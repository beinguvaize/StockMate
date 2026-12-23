// "Record payment" on a client's credit bill: one settle_client_payment call
// with this bill as p_bills, the call Collect payment and the web's Record
// payment make.
//
// The server writes the receipt, puts it on this bill first (then on the
// client's other open bills, oldest first; the rest stays as an advance),
// posts Cash & Bank and works out what the client owes. The phone used to
// insert the client_payments row itself, with nothing to say which bill it
// was for, so with an older bill open the money went on that one instead.
//
// Internet only, as it was. Nothing is queued.

import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_with_bills.dart';

/// Said when the server cannot take a payment for one named bill.
const String kBillPaymentNotOnServer =
    'The server cannot record a payment on one bill yet, so nothing was '
    'recorded. Use Collect payment on the client instead.';

/// The key for "record this amount, this way, on this bill": the same key
/// keeps the same op id until the server confirms (the web's salePaymentKey,
/// with the method, since the phone's sheet picks one).
String salePaymentKey(String saleId, double amount, String method) =>
    '$saleId|$amount|$method';

/// Records [amount] on the bill [saleId]. [payId] lives as long as the payment
/// sheet: the same bill, amount and method resend the same id until the server
/// confirms, and the server records an id once.
///
/// Throws a plain sentence when this money is certainly not in the books;
/// every server or network error is rethrown as it came, for the sheet to show
/// its real reason, and the id is kept for the retry.
Future<SettleAnswer> recordOnClientBill(
  RpcCall rpc,
  ActionId payId, {
  required String tenantId,
  required String clientId,
  required String saleId,
  required double amount,
  required String date,
  required String method,
  String? recordedBy,
}) async {
  final id = payId.forAction(salePaymentKey(saleId, amount, method));
  final resend = payId.sentBefore;
  payId.markSent();
  final dynamic answer;
  try {
    answer = await sendClientCollection(
      rpc,
      id: id,
      tenantId: tenantId,
      clientId: clientId,
      amount: amount,
      date: date,
      method: method,
      recordedBy: recordedBy,
      bills: [saleId],
    );
  } on TickedBillsNotOnServer {
    throw kBillPaymentNotOnServer;
  }
  payId.done();
  final what = readSettleAnswer(answer, resend: resend);
  // The id belongs to some other payment: this money was not recorded.
  if (what == SettleAnswer.notRecorded) throw kSettleNotRecorded;
  return what;
}
