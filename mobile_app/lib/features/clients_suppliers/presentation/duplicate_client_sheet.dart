import 'package:drift/drift.dart' show BooleanExpressionOperators;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/data/duplicate_clients.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:mobile_app/core/database/sync_service.dart' show JobStatus;

/// What the duplicate check compares a new client with: the shop it is for,
/// and the clients the phone holds plus those still waiting to send.
typedef DupSourceResult = ({String tenantId, List<DupCandidate> candidates});

/// Overridden in tests. Throws when nothing can be read; the caller logs that
/// and lets the add go on.
final duplicateClientSourceProvider =
    Provider<Future<DupSourceResult> Function()>((ref) => () async {
          final ctx = await ref.read(tenantContextProvider.future);
          final tenantId = ctx?.tenantId;
          if (tenantId == null) throw StateError('no shop');

          // The phone's client list (online, the saved copy, or the cache).
          var listed = <Client>[];
          Object? listError;
          try {
            listed = await ref
                .read(clientsProvider.future)
                .timeout(const Duration(seconds: 6));
          } catch (e) {
            listError = e;
            debugPrint('[dupClient] client list not read: $e');
          }

          // The send queue, read only.
          final db = ref.read(databaseProvider);
          final rows = await (db.select(db.syncMutations)
                ..where((t) =>
                    t.targetTable.equals('clients') &
                    t.status.isIn(JobStatus.owed)))
              .get();
          final ids = {for (final c in listed) c.id};
          final queued = queuedClientCandidates(rows, listed: ids);
          if (listed.isEmpty && listError != null && queued.isEmpty) {
            throw StateError('client list not read: $listError');
          }
          return (
            tenantId: tenantId,
            candidates: [
              for (final c in listed) DupCandidate(c, tenantId: tenantId),
              ...queued,
            ],
          );
        });

enum DupChoiceKind { open, addAnyway }

class DupChoice {
  final DupChoiceKind kind;
  final Client? client;
  const DupChoice.open(Client this.client) : kind = DupChoiceKind.open;
  const DupChoice.addAnyway()
      : kind = DupChoiceKind.addAnyway,
        client = null;
}

/// The sheet (canvas boards Phone 1, Phone 2, Phone 3). Returns null when it
/// is dismissed: nothing is saved and the form stays as it was.
Future<DupChoice?> showDuplicateClientSheet(
  BuildContext context, {
  required List<DupMatch> matches,
  bool forSale = false,
  DateTime? now,
}) =>
    showBlSheet<DupChoice>(
      context: context,
      builder: (_) => DuplicateClientSheet(
          matches: matches, forSale: forSale, now: now ?? DateTime.now()),
    );

class DuplicateClientSheet extends StatelessWidget {
  final List<DupMatch> matches;
  final bool forSale;
  final DateTime now;
  const DuplicateClientSheet(
      {super.key,
      required this.matches,
      required this.forSale,
      required this.now});

  static const _maxRows = 3;

  String _title() {
    if (matches.length > 1) return '${matches.length} clients look like this one';
    final m = matches.first;
    final name = m.client.name ?? 'This client';
    if (m.candidate.waitingToSend) {
      return '$name was added on this phone ${addedAgo(m.candidate.queuedAt!, now)}';
    }
    return '$name is already in your clients';
  }

  static String _same(DupMatch m) => m.sameName && m.samePhone
      ? 'the same name and phone number'
      : (m.sameName ? 'the same name' : 'the same phone number');

  String _sub() {
    if (matches.length > 1) {
      final String which;
      if (matches.length == 2) {
        final a = _same(matches[0]), b = _same(matches[1]);
        which = a == b ? 'Both have $a.' : 'One has $a, one has $b.';
      } else {
        which = 'Each has the same name or phone number.';
      }
      final none = matches.length == 2 ? 'neither' : 'none';
      return '$which Open the right one, or add a new client if $none is them.';
    }
    final m = matches.first;
    if (m.candidate.waitingToSend) {
      final what = m.sameName && m.samePhone
          ? 'Same name and phone.'
          : (m.sameName ? 'Same name.' : 'Same phone.');
      return '$what It has not reached the server yet, so it is not in the '
          'client list on other phones.';
    }
    final what = m.sameName && m.samePhone
        ? 'Same name and phone number'
        : (m.sameName ? 'Same name' : 'Same phone number');
    return '$what as the client you are adding. Open them instead, so all '
        'their bills stay in one account.';
  }

  String? _fine() {
    if (matches.length > 1) return 'Two different people can share a name or a phone.';
    final m = matches.first;
    if (m.candidate.waitingToSend) return null;
    return m.sameName
        ? 'Two different people can share a name. Add anyway keeps both.'
        : 'Two different people can share a phone. Add anyway keeps both.';
  }

  @override
  Widget build(BuildContext context) {
    final single = matches.length == 1;
    final shown = matches.take(_maxRows).toList();
    final more = matches.length - shown.length;
    final fine = _fine();
    void pick(DupChoice c) => Navigator.of(context).pop(c);
    final mainName = matches.first.client.name ?? 'client';
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      label: _title(),
      explicitChildNodes: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(2, 8, 2, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                width: 46,
                height: 46,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                    color: Bl.amberSoft, shape: BoxShape.circle),
                child: const BlIcon(BlIcons.users,
                    size: 22, color: Bl.amberDeep),
              ),
            ),
            const SizedBox(height: 12),
            Text(_title(),
                style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)
                    .copyWith(height: 1.25)),
            const SizedBox(height: 6),
            Text(_sub(),
                style: Bl.inter(13.5, c: Bl.body).copyWith(height: 1.45)),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              decoration: BoxDecoration(
                  color: Bl.tile, borderRadius: BorderRadius.circular(16)),
              child: Column(
                children: [
                  for (var i = 0; i < shown.length; i++)
                    _MatchRow(
                      match: shown[i],
                      index: i,
                      last: i == shown.length - 1 && more == 0,
                      single: single,
                      onOpen: single
                          ? null
                          : () => pick(DupChoice.open(shown[i].client)),
                    ),
                  if (more > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text('and $more more',
                          textAlign: TextAlign.center,
                          style: Bl.inter(12.5,
                              w: FontWeight.w500, c: Bl.body)),
                    ),
                ],
              ),
            ),
            if (single) ...[
              const SizedBox(height: 14),
              BlButton(
                  forSale
                      ? 'Use $mainName on this bill'
                      : 'Open $mainName',
                  onTap: () => pick(DupChoice.open(matches.first.client))),
              const SizedBox(height: 8),
            ] else
              const SizedBox(height: 14),
            BlButton('Add anyway',
                kind: BlButtonKind.soft,
                onTap: () => pick(const DupChoice.addAnyway())),
            if (fine != null) ...[
              const SizedBox(height: 10),
              Text(fine,
                  textAlign: TextAlign.center,
                  style: Bl.inter(12, w: FontWeight.w500, c: Bl.body)
                      .copyWith(height: 1.45)),
            ],
          ],
        ),
      ),
    );
  }
}

class _MatchRow extends StatelessWidget {
  final DupMatch match;
  final int index;
  final bool last;
  final bool single;
  final VoidCallback? onOpen;
  const _MatchRow(
      {required this.match,
      required this.index,
      required this.last,
      required this.single,
      this.onOpen});

  Widget _chip(String t) => Container(
        margin: const EdgeInsets.only(top: 4, right: 4),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
            color: Bl.amberSoft, borderRadius: BorderRadius.circular(999)),
        child: Text(t,
            style: Bl.tight(10.5,
                w: FontWeight.w600, ls: 0, c: Bl.amberDeep)),
      );

  @override
  Widget build(BuildContext context) {
    final c = match.client;
    final name = c.name ?? '';
    final waiting = match.candidate.waitingToSend;
    final owes = c.outstandingBalance ?? 0;
    final phone = showPhone(c.phone);
    final address = (c.address ?? '').trim();
    // Phone 1: phone · address, Owes on the right. Phone 2: the right side
    // is Open, so a row with no address shows what it owes instead.
    // Phone 3: a client waiting to send owes nothing yet.
    final second = waiting
        ? 'Owes ${Money.inr(owes)}'
        : (address.isNotEmpty
            ? address
            : (single ? '' : 'Owes ${Money.inr(owes)}'));
    final sub = [
      if (phone.isNotEmpty) phone,
      if (second.isNotEmpty) second,
    ].join(' · ');
    final (Color bg, Color fg) = waiting
        ? (Bl.greenSoft, Bl.green)
        : (index.isEven ? (Bl.amberSoft, Bl.amberDeep) : (Bl.blueSoft, Bl.blue));
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 11),
      decoration: BoxDecoration(
        border: last
            ? null
            : const Border(bottom: BorderSide(color: Color(0xFFECEBE9))),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
            child: Text(BlPartyAvatar.initials(name),
                style: Bl.tight(13, w: FontWeight.w700, ls: 0, c: fg)),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.tight(14.5, w: FontWeight.w600)),
                if (sub.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Bl.inter(12, c: const Color(0xFF7A8088))),
                  ),
                Wrap(children: [
                  if (match.sameName) _chip('Same name'),
                  if (match.samePhone) _chip('Same phone'),
                ]),
                if (waiting)
                  Container(
                    margin: const EdgeInsets.only(top: 4),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFF7EA),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: const Color(0xFFF6D9AE)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const BlIcon(BlIcons.clock,
                            size: 11, color: Bl.amberDeep, stroke: 2.6),
                        const SizedBox(width: 4),
                        Text(SyncStrings.waitingRow,
                            style: Bl.tight(10.5,
                                w: FontWeight.w600, ls: 0, c: Bl.amberDeep)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (onOpen != null) ...[
            const SizedBox(width: 8),
            BlTap(
              label: 'Open $name',
              onTap: onOpen,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(
                    color: Bl.amber, borderRadius: BorderRadius.circular(999)),
                child: Text('Open',
                    style: Bl.tight(12.5,
                        w: FontWeight.w600, ls: 0, c: Bl.white)),
              ),
            ),
          ] else if (single && !waiting) ...[
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text('Owes',
                    style: Bl.inter(11, w: FontWeight.w500, c: Bl.mute)),
                Text(Money.inr(owes),
                    style: Bl.tight(14.5, w: FontWeight.w600)),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Logs a failed check. The add goes on; the failure is never silent.
void logDuplicateCheckFailure(Object e, StackTrace st) =>
    debugPrint('[dupClient] duplicate check failed, add not blocked: $e\n$st');
