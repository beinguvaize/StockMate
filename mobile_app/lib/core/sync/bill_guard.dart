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

/// Every waiting bill of client [clientId] on the server first.
Future<bool> ensureClientBillsOnServer(BuildContext context, String? clientId) =>
    _run(context, (s) => s.ensureClientBillsSent(clientId));

/// Every waiting bill on the server first.
Future<bool> ensureAllBillsOnServer(BuildContext context) =>
    _run(context, (s) => s.ensureAllBillsSent());
