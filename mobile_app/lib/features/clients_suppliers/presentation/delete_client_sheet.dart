// Account Statement → More → Delete client (boards P4, P4b, P4c).
//
// The delete is the web's: one soft delete of the clients row (deleted_at),
// online only. Their bills and payments are not touched.
//
// Owner choice B: a client who owes money, or holds an advance, cannot be
// deleted; the amount would drop out of "Owed to you" and the reminders. The
// phone checks the balance on the SERVER just before asking (never a figure
// it holds), and a refusal from the server itself (the web developer is
// adding one) is shown in its own words.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/sync/money_refresh.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';

const kNeedsInternetClient = 'Deleting a client needs the internet.';

/// What the sheet shows, decided from the server's balance.
enum ClientDeleteState { owes, advance, settled }

ClientDeleteState clientDeleteState(double balance) => balance > 0.5
    ? ClientDeleteState.owes
    : balance < -0.5
        ? ClientDeleteState.advance
        : ClientDeleteState.settled;

/// Returns true once the client is deleted. [onCollect] opens Collect
/// payment (the blocked sheet's button). [unpaidBills] says "on N bills".
Future<bool> confirmDeleteClient(BuildContext context, WidgetRef ref,
    {required Client client, int? unpaidBills, VoidCallback? onCollect}) async {
  final r = await showBlSheet<String>(
    context: context,
    builder: (_) =>
        DeleteClientSheet(client: client, unpaidBills: unpaidBills),
  );
  if (r == 'collect') {
    onCollect?.call();
    return false;
  }
  if (r != 'deleted') return false;
  invalidateMoneyScreens(ref, clientId: client.id);
  return true;
}

class DeleteClientSheet extends ConsumerStatefulWidget {
  final Client client;
  final int? unpaidBills;
  const DeleteClientSheet({super.key, required this.client, this.unpaidBills});

  @override
  ConsumerState<DeleteClientSheet> createState() => _DeleteClientSheetState();
}

class _DeleteClientSheetState extends ConsumerState<DeleteClientSheet> {
  double? _balance;
  String? _loadError;
  bool _busy = false;
  String? _error;

  String get name => (widget.client.name ?? '').trim().isEmpty
      ? 'This client'
      : widget.client.name!.trim();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loadError = null;
      _balance = null;
    });
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      final b = await onlineOnly(api, kNeedsInternetClient,
          () => api.clientBalance(ctx.tenantId, widget.client.id));
      if (b == null) throw 'This client was not found. It may already be deleted.';
      if (mounted) setState(() => _balance = b);
    } catch (e) {
      if (mounted) {
        setState(() => _loadError = e is String
            ? e
            : 'Could not check what $name owes. Check your internet and try '
                'again. (${serverReason(e)})');
      }
    }
  }

  Future<void> _delete() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = ref.read(moneyActionsProvider);
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) throw 'No shop. Sign in again.';
      await onlineOnly(api, kNeedsInternetClient,
          () => api.deleteClient(ctx.tenantId, widget.client.id));
      if (mounted) Navigator.of(context).pop('deleted');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = writeFailureText(e, where: 'the Clients list');
      });
    }
  }

  Widget _avatar() => Center(child: BlTintAvatar(name, size: 48));

  Widget _title(String t) => Semantics(
        header: true,
        child: Text(t,
            textAlign: TextAlign.center,
            style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
      );

  Widget _para(String t, {Color c = Bl.body, FontWeight w = FontWeight.w400}) =>
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(t,
            textAlign: TextAlign.center,
            style: Bl.inter(13.5, w: w, c: c, h: 1.45)),
      );

  Widget _errorBox(String text) => Container(
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
            color: Bl.redSoft, borderRadius: BorderRadius.circular(12)),
        child: Text(text,
            style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
      );

  @override
  Widget build(BuildContext context) {
    final kids = <Widget>[const SizedBox(height: 6), _avatar(), const SizedBox(height: 10)];
    final b = _balance;
    if (_loadError != null) {
      kids.addAll([
        _title('Delete $name?'),
        _errorBox(_loadError!),
        const SizedBox(height: 14),
        BlButton('Try again', onTap: _load),
        const SizedBox(height: 8),
        BlButton('Close',
            kind: BlButtonKind.soft, onTap: () => Navigator.of(context).pop()),
      ]);
    } else if (b == null) {
      kids.addAll([
        _title('Delete $name?'),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 24),
          child: Center(
              child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
        ),
      ]);
    } else {
      switch (clientDeleteState(b)) {
        case ClientDeleteState.owes:
          final n = widget.unpaidBills ?? 0;
          kids.addAll([
            _title('$name cannot be deleted yet'),
            _para('They still owe you ${Money.inr(b)}'
                '${n > 0 ? ' on $n bill${n == 1 ? '' : 's'}' : ''}.',
                c: Bl.ink, w: FontWeight.w600),
            _para('Collect it or settle the account first, so the amount is not lost.'),
            const SizedBox(height: 14),
            BlButton('Collect payment',
                onTap: () => Navigator.of(context).pop('collect')),
            const SizedBox(height: 8),
            BlButton('Close',
                kind: BlButtonKind.soft,
                onTap: () => Navigator.of(context).pop()),
          ]);
        case ClientDeleteState.advance:
          kids.addAll([
            _title('$name cannot be deleted yet'),
            _para('They have ${Money.inr(-b)} with you as an advance.',
                c: Bl.ink, w: FontWeight.w600),
            _para('Use it on a bill or pay it back first, so the amount is not lost.'),
            const SizedBox(height: 14),
            BlButton('Close',
                kind: BlButtonKind.soft,
                onTap: () => Navigator.of(context).pop()),
          ]);
        case ClientDeleteState.settled:
          kids.addAll([
            _title('Delete $name?'),
            _para('They are taken off your Clients list. Their past bills and '
                'payments are not deleted.'),
            if (_error != null) _errorBox(_error!),
            const SizedBox(height: 14),
            BlButton('Delete client',
                kind: BlButtonKind.danger,
                loading: _busy,
                onTap: _busy ? null : _delete),
            const SizedBox(height: 8),
            BlButton('Keep',
                kind: BlButtonKind.soft,
                onTap: _busy ? null : () => Navigator.of(context).pop()),
          ]);
      }
    }
    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: kids,
      ),
    );
  }
}
