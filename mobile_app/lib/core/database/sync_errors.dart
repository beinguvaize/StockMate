// How the outbox reads a failure, and what the owner is told about it.
//
// The whole offline-sale design rests on one split:
//
//   transport  The request may or may not have reached the server. It may even
//              have COMMITTED (a timeout after the server wrote the sale). The
//              only safe move is to keep the job and replay it: every queued
//              RPC carries a client-made id and the server's replay guard turns
//              a second delivery into a no-op. Never "Not saved".
//
//   auth       The server would accept the job once the cashier signs in again
//              (an expired or revoked session). Keep it, say why.
//
//   refused    The server answered and said no: not enough stock, credit limit,
//              access denied, a bad payload. Replaying the same call cannot
//              succeed, so retrying it on a timer only hides it. It is parked as
//              FAILED and shown to the owner with the reason and what to do.
//
// Kept free of Flutter and Drift so it can be tested on its own.

import 'dart:async';
import 'dart:io' show SocketException, HandshakeException;

import 'package:http/http.dart' as http show ClientException;
import 'package:mobile_app/features/purchases/data/purchase_gst.dart' show purchaseGstRefusal;
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, AuthException, AuthRetryableFetchException;

enum FailureKind { transport, auth, refused }

/// Said when a bill made on this phone is not on the server yet and an action
/// that needs it there (a return) has to wait for it.
const kBillStillSavingText =
    'This bill is still being saved. Try again in a moment.';

/// process_sales_return refused because its bill is not on the server
/// (sales_returns_sale_id_fkey, 23503): the bill is still on its way.
bool isReturnBillMissing(Object e) =>
    e is PostgrestException &&
    e.code == '23503' &&
    '${e.message} ${e.details} ${e.hint}'.contains('sales_returns_sale_id_fkey');

/// Postgres / PostgREST codes that describe the server's state at that moment,
/// not the request. A replay later can succeed.
const _transientCodes = <String>{
  '57014', // statement timeout / cancelled
  '40001', // serialization failure
  '40P01', // deadlock
  '53300', // too many connections
  '53400', // configuration limit exceeded
  '08000', '08003', '08006', // connection exceptions
  'PGRST000', 'PGRST001', 'PGRST002', 'PGRST003', // PostgREST could not reach / pool timeout
};

/// Codes that mean "your session is not valid right now".
const _authCodes = <String>{'PGRST301', 'PGRST302', '401'};

FailureKind classifyFailure(Object e) {
  if (e is TimeoutException || e is SocketException || e is HandshakeException) {
    return FailureKind.transport;
  }
  if (e is AuthRetryableFetchException) return FailureKind.transport;
  if (e is AuthException) return FailureKind.auth;
  if (e is PostgrestException) {
    final code = (e.code ?? '').toUpperCase();
    if (_authCodes.contains(code) || e.message.toLowerCase().contains('jwt expired')) {
      return FailureKind.auth;
    }
    if (_transientCodes.contains(code)) return FailureKind.transport;
    // A gateway in front of PostgREST answers 5xx with an HTML or empty body;
    // postgrest-dart then reports the HTTP status as the code. The request
    // may have committed behind the gateway, so it is a transport failure.
    // Only a three-digit code is an HTTP status. SQLSTATEs are five
    // characters and are often all digits too: 23514 (check_violation) is the
    // negative-stock refusal, and reading it as "5xx" would retry it forever.
    final asInt = code.length == 3 ? int.tryParse(code) : null;
    if (asInt != null && (asInt >= 500 || asInt == 408 || asInt == 429)) {
      return FailureKind.transport;
    }
    return FailureKind.refused;
  }
  // http ClientException, platform socket errors wrapped in other types, DNS
  // failures: anything the server did not answer is transport.
  return FailureKind.transport;
}

/// True only when the request provably never left the phone: the socket
/// could not connect (no route, DNS, refused). A SocketException that says the
/// connection was reset or closed can come AFTER the request was sent, so it is
/// not "never left". A timeout, a 5xx, 408/429 or a ClientException never is.
///
/// The same socket failure also arrives wrapped, as text: the sign-in refresh
/// that runs BEFORE a write throws `AuthRetryableFetchException(message:
/// ClientException with SocketException: Failed host lookup ...)`, and the
/// http client throws `ClientException with SocketException: ...`. Those count
/// only when the text names a connect-time cause (host lookup, no route,
/// refused, errno 7 / 101 / 111 / 113): the wrapper loses the type, so it has
/// to say so in words. A wrapped "connection reset" never counts.
bool requestNeverLeft(Object e) {
  if (e is SocketException) {
    final m = '${e.message} ${e.osError?.message ?? ''}'.toLowerCase();
    return !_afterSend(m);
  }
  if (e is AuthRetryableFetchException || _isClientException(e)) {
    return connectTimeSocketText(e.toString());
  }
  return false;
}

bool _afterSend(String m) =>
    m.contains('reset') ||
    m.contains('closed') ||
    m.contains('broken pipe') ||
    m.contains('terminated') ||
    m.contains('aborted');

bool _isClientException(Object e) => e is http.ClientException;

/// True when [text] describes a socket that never connected. Used for the
/// wrapped forms above, where only the text survives.
bool connectTimeSocketText(String text) {
  final m = text.toLowerCase();
  if (!m.contains('socketexception')) return false;
  if (_afterSend(m)) return false;
  return m.contains('failed host lookup') ||
      m.contains('no address associated with hostname') ||
      m.contains('nodename nor servname') ||
      m.contains('network is unreachable') ||
      m.contains('no route to host') ||
      m.contains('connection refused') ||
      RegExp(r'errno = (7|8|101|111|113)\b').hasMatch(m);
}

/// What the owner calls a queued job, for "the ___ was refused".
String jobNoun(String? rpcName) {
  switch (rpcName) {
    case 'process_purchase':
      return 'purchase';
    case 'settle_client_payment':
      return 'payment';
    case 'adjust_inventory_atomic':
      return 'stock adjustment';
    case 'void_sale':
      return 'cancellation';
    case 'process_sale':
    case null:
      return 'sale';
    default:
      return 'entry';
  }
}

/// The owner-facing explanation of a refused job.
class RefusalInfo {
  final String title;
  final String reason;
  final String whatToDo;
  const RefusalInfo(this.title, this.reason, this.whatToDo);
}

/// Pull the sentence out of a stored error string. process_sale raises
/// `MARKER: readable sentence`; the outbox stores `e.toString()`, which wraps
/// that in `PostgrestException(message: ..., code: ...)`.
String _messageOf(String raw) {
  final m = RegExp(r'message:\s*(.*?)(?:,\s*code:|,\s*details:|\)$)', dotAll: true)
      .firstMatch(raw);
  return (m?.group(1) ?? raw).trim();
}

/// The sentence of a refusal without its `MARKER:` in front.
String serverSentence(String raw) => _messageOf(raw)
    .replaceFirst(RegExp(r'^[A-Z][A-Z0-9]*(_[A-Z0-9]+)+:\s*'), '')
    .trim();

/// A queued cancellation (void_sale) as it is called on the screens.
String cancellationTitle(String billNo) => 'Cancellation of bill $billNo';

/// Discarding it drops the cancellation, never the bill.
const cancellationDiscardTitle = 'Discard this cancellation?';
String cancellationDiscardBody(String billNo) =>
    'Bill $billNo stays in your books and is NOT cancelled. Only the '
    'cancellation waiting on this phone is dropped. To take the bill out '
    'later, delete it from its menu in Sales.';

RefusalInfo _describeRefusedCancellation(String raw, String msg) {
  const stays = 'The bill stays in the books and is not cancelled. ';
  if (raw.contains('Unconfirmed')) {
    return const RefusalInfo(
      'May already be cancelled',
      'The phone lost the reply, so it cannot tell whether the bill was cancelled.',
      'Open the bill in the sales list. If it is voided, tap Discard. If it is '
          'not, tap Retry.',
    );
  }
  if (raw.contains('Access denied') || raw.contains('42501') || raw.contains('permission denied')) {
    return const RefusalInfo(
      'Not allowed',
      'This login may not cancel this bill.',
      '${stays}Sign in as the owner or an allowed staff member, then tap Retry.',
    );
  }
  if (raw.contains('PGRST203') || raw.contains('PGRST202')) {
    return const RefusalInfo(
      'App and server out of step',
      'The server could not match this request.',
      '${stays}Update the app, then tap Retry.',
    );
  }
  if (RegExp(r'^Sale .* not found$').hasMatch(msg)) {
    return const RefusalInfo(
      'Bill not found',
      'The server does not have this bill, so there is nothing to cancel.',
      'Look for the bill in the sales list. If it is not there, tap Discard.',
    );
  }
  // A sentence written for the shop is raised as P0001 or 22023; any other
  // code is the database's own wording, which stays behind Details.
  final code = RegExp(r'code:\s*([A-Za-z0-9]+)').firstMatch(raw)?.group(1);
  final ours = msg.isNotEmpty && (code == null || code == 'P0001' || code == '22023');
  return RefusalInfo(
    'Server refused the cancellation',
    ours
        ? serverSentence(raw)
        : 'The server could not cancel it.',
    '${stays}Fix the cause and tap Retry, or tap Discard to keep the bill.',
  );
}

/// [rpcName] is the job's RPC, so a refused purchase is not called a sale.
RefusalInfo describeRefusal(String? lastError, {String? rpcName}) {
  final raw = lastError ?? '';
  final noun = jobNoun(rpcName);
  final msg = _messageOf(raw);
  if (rpcName == 'void_sale') return _describeRefusedCancellation(raw, msg);
  String after(String marker) =>
      msg.replaceFirst(RegExp('^.*?$marker:\\s*'), '').trim();

  if (raw.contains('NEGATIVE_STOCK_BLOCKED')) {
    return RefusalInfo(
      'Not enough stock',
      after('NEGATIVE_STOCK_BLOCKED'),
      'The shop is set to stop sales below zero stock, and another sale or '
          'device used the stock first. Record the purchase or correct the stock, '
          'then tap Retry. Or tap Discard and ring the bill again.',
    );
  }
  if (raw.contains('CREDIT_LIMIT_EXCEEDED')) {
    return RefusalInfo(
      'Credit limit reached',
      after('CREDIT_LIMIT_EXCEEDED'),
      'Collect a payment from the customer or raise their credit limit, then '
          'tap Retry. Or tap Discard and ring it again as a cash sale.',
    );
  }
  // Plan limits (20270207): show the sentence, never the PLAN_..._LIMIT: tag.
  if (raw.contains('PLAN_BILL_LIMIT')) {
    return RefusalInfo(
      'Monthly bill limit reached',
      after('PLAN_BILL_LIMIT'),
      'The bill is NOT in the books. Upgrade the plan in Settings, then tap '
          'Retry. Or tap Discard.',
    );
  }
  if (raw.contains('PLAN_USER_LIMIT')) {
    return RefusalInfo(
      'Login limit reached',
      after('PLAN_USER_LIMIT'),
      'Switch off a login or upgrade the plan, then try again.',
    );
  }
  final gst = purchaseGstRefusal(raw);
  if (gst != null) {
    return RefusalInfo(gst.title, msg, gst.whatToDo);
  }
  if (raw.contains('Access denied') || raw.contains('42501') || raw.contains('permission denied')) {
    return RefusalInfo(
      'Not allowed',
      msg,
      'This account is not allowed to record this sale for the shop. Sign in '
          'as the owner or an allowed staff member, then tap Retry.',
    );
  }
  if (raw.contains('PGRST203') || raw.contains('PGRST202')) {
    return RefusalInfo(
      'App and server out of step',
      msg,
      'The server could not match this request. Update the app, then tap '
          'Retry. Do not discard: the bill is kept safely on this phone.',
    );
  }
  if (raw.contains('Unconfirmed')) {
    return RefusalInfo(
      'May already be recorded',
      'The phone lost the reply, so it cannot tell whether the $noun went through.',
      'Open Stock History and look for it. If it is there, tap Discard. If '
          'it is not, tap Retry. It is never sent again on its own.',
    );
  }
  final again = rpcName == 'process_sale' || rpcName == null
      ? 'ring the bill again'
      : 'enter it again';
  return RefusalInfo(
    'Server refused the $noun',
    msg.isEmpty ? 'No reason was given.' : msg,
    'The $noun is NOT in the books yet. Fix the cause and tap Retry, or tap '
        'Discard and $again. Send this screen to support if unsure.',
  );
}
