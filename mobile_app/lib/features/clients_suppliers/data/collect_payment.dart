import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'package:mobile_app/core/database/sync_errors.dart';

/// A client's payment in, exactly as web Collect Payment sends it: ONE call
/// to settle_client_payment with no bill ids. The server spreads the money
/// over the client's unpaid bills, oldest first, raises those bills' paid
/// amounts, and writes the receipt row for the part it did not put on a cash
/// sale. The phone writes nothing else: no client_payments row, no sale or
/// invoice paid amount.
///
/// The server function takes exactly these eight parameters. Anything else
/// (the old `p_invoice_ids`) makes PostgREST find no function at all.
///
/// [id] is the operation id. A replay from the offline queue sends the same
/// map, so the same id, and the server's processed_ops check makes the
/// second delivery a no-op: a lost reply can be retried without paying twice.
Map<String, dynamic> settleClientPaymentParams({
  required String id,
  required String tenantId,
  required String clientId,
  required double amount,
  required String date,
  required String method,
  String? notes,
  String? recordedBy,
}) => {
  'p_id': id,
  'p_tenant_id': tenantId,
  'p_client_id': clientId,
  'p_amount': amount,
  'p_date': date,
  'p_method': method,
  'p_notes': (notes == null || notes.trim().isEmpty) ? null : notes.trim(),
  'p_recorded_by': recordedBy,
};

/// The only RPC this write uses.
const kSettleClientPayment = 'settle_client_payment';

/// Shown beside the bills on Collect Payment: the phone cannot pick bills.
const kOldestBillsFirst =
    'Payment goes to the oldest bills first. The books decide which bills '
    'it pays; bills cannot be picked here.';

/// What the phone says after the call. `queued` is true when the payment
/// was kept on the phone to send (offline, behind older jobs, or the reply
/// was lost): it may already have saved, and the resend cannot save twice.
String collectDoneText(String amountText, {required bool queued}) => queued
    ? '$amountText kept on this phone and will be sent. If the connection '
          'dropped it may already have saved; it will not be counted twice.'
    : '$amountText payment recorded';

/// The words for a failed payment. A refusal is the server's own reason
/// (nothing saved). Anything else may have saved: never "not saved".
String collectFailText(Object e) {
  if (classifyFailure(e) == FailureKind.refused) {
    final reason = e is PostgrestException ? e.message : '$e';
    return 'Payment not saved: $reason';
  }
  final why = e is TimeoutException
      ? 'The server took too long to answer.'
      : e is PostgrestException
      ? 'The server answered ${e.code ?? ''} ${e.message}'.trim()
      : '$e';
  return 'May have saved: the reply was lost. Check the client\'s payments '
      'before trying again. ($why)';
}
