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
import 'package:mobile_app/core/update/distribution.dart';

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
      return 'void';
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

/// [rpcName] is the job's RPC, so a refused purchase is not called a sale.
RefusalInfo describeRefusal(String? lastError, {String? rpcName}) {
  final raw = lastError ?? '';
  final noun = jobNoun(rpcName);
  final msg = _messageOf(raw);
  String after(String marker) =>
      msg.replaceFirst(RegExp('^.*?$marker:\\s*'), '').trim();
  // The server's plan sentences end "Upgrade the plan ...": not in Play.
  String plan(String marker) => isPlayBuild
      ? after(marker)
          .split(RegExp(r'(?<=\.)\s+'))
          .where((x) => !x.toLowerCase().contains('upgrade'))
          .join(' ')
      : after(marker);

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
      plan('PLAN_BILL_LIMIT'),
      isPlayBuild
          ? 'The bill is NOT in the books. Your plan does not include more bills '
              'this month. Tap Retry or Discard.'
          : 'The bill is NOT in the books. Upgrade the plan in Settings, then tap '
              'Retry. Or tap Discard.',
    );
  }
  if (raw.contains('PLAN_USER_LIMIT')) {
    return RefusalInfo(
      'Login limit reached',
      plan('PLAN_USER_LIMIT'),
      isPlayBuild
          ? 'Your plan does not include another login. Switch off a login, then try again.'
          : 'Switch off a login or upgrade the plan, then try again.',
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
