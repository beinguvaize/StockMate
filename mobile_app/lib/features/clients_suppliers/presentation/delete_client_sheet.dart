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
import 'package:mobile_app/core/design/bl_refused.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart' show blTrashIcon;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/sync/money_refresh.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';

const kNeedsInternetClient = 'Deleting a client needs the internet.';

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "42 bills, last 2 Nov" (board 17).
String billsKeptText(int count, String? last) {
  final d = DateTime.tryParse(last ?? '');
  final when = d == null ? '' : ', last ${d.day} ${_mon[d.month - 1]}';
  return count == 0 ? 'No bills' : '$count bill${count == 1 ? '' : 's'}$when';
}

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
    {required Client client,
    int? unpaidBills,
    String? billsNote,
    VoidCallback? onCollect}) async {
  final r = await showBlSheet<String>(
    context: context,
    builder: (_) => DeleteClientSheet(
        client: client, unpaidBills: unpaidBills, billsNote: billsNote),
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
  /// Why [unpaidBills] may be short; null when every bill was read.
  final String? billsNote;
  const DeleteClientSheet(
      {super.key, required this.client, this.unpaidBills, this.billsNote});

  @override
  ConsumerState<DeleteClientSheet> createState() => _DeleteClientSheetState();
}

class _DeleteClientSheetState extends ConsumerState<DeleteClientSheet> {
  double? _balance;

  /// Board 17's "Bills kept". Null: not read (the row is left out).
  ({int count, String? last})? _kept;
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
      // What stays behind, for the confirmation. Display only: a failed read
      // leaves the row out and is logged, never blocks the delete.
      ({int count, String? last})? kept;
      if (clientDeleteState(b) == ClientDeleteState.settled) {
        try {
          kept = await api.clientBillsKept(ctx.tenantId, widget.client.id);
        } catch (e) {
          debugPrint('[client-delete] bills kept not read: $e');
        }
      }
      if (mounted) {
        setState(() {
          _balance = b;
          _kept = kept;
        });
      }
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
      debugPrint('[client-delete] ${widget.client.id} failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = writeFailureText(e, where: 'the Clients list');
      });
    }
  }

  Widget _avatar() => Center(child: BlTintAvatar(name, size: 48));

  Widget _bin() => Center(
        child: Container(
          width: 48,
          height: 48,
          alignment: Alignment.center,
          decoration:
              const BoxDecoration(color: Bl.redSoft, shape: BoxShape.circle),
          child: const BlIcon(blTrashIcon, size: 20, color: Bl.redDeep),
        ),
      );

  Widget _detail(String label, String value, {bool last = false}) => Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: last
            ? null
            : const BoxDecoration(
                border: Border(bottom: BorderSide(color: Color(0xFFECEBE9)))),
        child: Row(
          children: [
            Text(label, style: Bl.inter(13.5, w: FontWeight.w500, c: Bl.body)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(value,
                  textAlign: TextAlign.right,
                  style: Bl.tight(14, w: FontWeight.w600)),
            ),
          ],
        ),
      );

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
          kids
            ..clear()
            ..addAll(blRefusedBody(
              title: 'Delete $name?',
              heading: 'They still owe you ${Money.inr(b)}'
                  '${n > 0 ? ' on $n bill${n == 1 ? '' : 's'}' : ''}',
              reason: 'Collect it or settle the account first, so the amount '
                  'is not lost from Owed to you and the reminders.'
                  '${widget.billsNote == null || n == 0 ? '' : ' ${widget.billsNote}'}',
              next: BlNextStep(
                  'Collect payment', () => Navigator.of(context).pop('collect')),
              onClose: () => Navigator.of(context).pop(),
            ));
        case ClientDeleteState.advance:
          kids
            ..clear()
            ..addAll(blRefusedBody(
              title: 'Delete $name?',
              heading: 'They have ${Money.inr(-b)} with you as an advance',
              reason: 'Use it on a bill or pay it back first, so the amount '
                  'is not lost.',
              onClose: () => Navigator.of(context).pop(),
            ));
        case ClientDeleteState.settled:
          final kept = _kept;
          kids
            ..clear()
            ..addAll([
              const SizedBox(height: 6),
              _bin(),
              const SizedBox(height: 10),
              _title('Delete $name?'),
              _para('They are taken off your Clients list. Their past bills '
                  'and payments stay in Sales and in your reports.'),
              Container(
                margin: const EdgeInsets.only(top: 14),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                    color: Bl.tile, borderRadius: BorderRadius.circular(12)),
                child: Column(
                  children: [
                    _detail('Balance', 'Settled, ${Money.inr(0)}',
                        last: kept == null),
                    if (kept != null)
                      _detail('Bills kept', billsKeptText(kept.count, kept.last),
                          last: true),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Text('To bring them back, add the client again.',
                  textAlign: TextAlign.center,
                  style: Bl.inter(12, w: FontWeight.w500, c: Bl.body, h: 1.45)),
              if (_error != null) _errorBox(_error!),
              const SizedBox(height: 16),
              BlSlide('Slide to delete client',
                  danger: true, onConfirmed: _delete),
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
