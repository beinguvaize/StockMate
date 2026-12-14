// Before an action that needs a bill on the server (print or share through
// the web app, a payment or collection, a return, an edit, a void, a GST
// conversion, Close Day): a bill still waiting on this phone (send_bills_mode)
// is sent first, with the bills queued before it, and the action carries on.
// Only when that send fails is the action refused, with the reason.
//
// A bill that is not waiting (at_once, the default) is untouched: these are
// no-ops and every action behaves exactly as in 1.7.41.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

SyncService _svc(BuildContext context) =>
    ProviderScope.containerOf(context, listen: false).read(syncServiceProvider);

void _say(BuildContext context, String reason) {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
    key: const Key('bill-not-sent'),
    content: Text(reason),
    duration: const Duration(seconds: 6),
  ));
}

Future<bool> _run(BuildContext context, Future<void> Function(SyncService) send) async {
  try {
    await send(_svc(context));
    return true;
  } on BillNotSentException catch (e) {
    _say(context, e.reason);
    return false;
  }
}

/// Sale [saleId] on the server first. False (and the reason shown) if not.
Future<bool> ensureBillOnServer(BuildContext context, String? saleId) =>
    saleId == null || saleId.isEmpty
        ? Future.value(true)
        : _run(context, (s) => s.ensureBillSent(saleId));

/// Before a return: sale [saleId] on the server first, whether it is a
/// waiting bill or a sale queued at once because it could not be sent
/// ([SyncService.ensureSaleOnServer]). False (and the reason shown) if not.
Future<bool> ensureSaleSavedForReturn(BuildContext context, String? saleId) =>
    saleId == null || saleId.isEmpty
        ? Future.value(true)
        : _run(context, (s) => s.ensureSaleOnServer(saleId));

/// Every waiting bill of client [clientId] on the server first.
Future<bool> ensureClientBillsOnServer(BuildContext context, String? clientId) =>
    _run(context, (s) => s.ensureClientBillsSent(clientId));

/// Every waiting bill on the server first.
Future<bool> ensureAllBillsOnServer(BuildContext context) =>
    _run(context, (s) => s.ensureAllBillsSent());

/// Before a client statement: that client's bills still waiting on this
/// phone are sent first, one by one in the order made (each with the bills
/// queued before it). Null when none are left waiting; otherwise the plain
/// reason, and the statement must not be built (it would leave them out).
Future<String?> sendClientBillsBeforeStatement(SyncService svc, String clientId) async {
  final mine = [
    for (final b in await svc.waitingBills())
      if (b.clientId == clientId) b
  ];
  try {
    for (final b in mine) {
      await svc.ensureBillSent(b.saleId);
    }
    return null;
  } on BillNotSentException catch (e) {
    return e.reason;
  }
}

/// The statement cannot be made yet: the reason, with Send now (or Try
/// again after a refusal). True when the person wants another try.
Future<bool> showStatementBillsNotSent(BuildContext context, String reason,
        {bool refused = false}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('statement-bills-not-sent'),
        title: const Text('Bills not sent yet'),
        content: Text('$reason\n\nThe statement would leave them out, so it is '
            'not made until they are on the server.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
          TextButton(
              key: const Key('statement-send-again'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(refused ? 'Try again' : 'Send now')),
        ],
      ),
    ) ==
    true;
