// SyncDiagnosticsScreen
//
// Remote-support tool. Sales / RPCs that failed to reach Supabase sit in the
// local `sync_mutations` table (Drift). When a client is in a remote location
// and ADB is not an option, this screen lets them:
//
//   1. See every PENDING / PROCESSING / FAILED job + its last_error.
//   2. Force a retry (resets FAILED → PENDING, calls sync()).
//   3. Export the queue as JSON and share via WhatsApp / Gmail / etc. so an
//      admin can replay the calls server-side.
//
//   4. Discard one the server refused. The server is asked first whether it
//      has it (core/sync/discard_check.dart). What was discarded stays listed
//      below the queue, so the owner can look it up.

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' as drift;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart' show syncOnlineProvider;
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/database/sync_service.dart' show JobStatus;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/discard_check.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

const _grey = Color(0xFF7A8088);

/// What a queued change is, in the owner's words.
String syncJobTitle(String action, String targetTable, String? rpcName) {
  final key = (action == 'rpc' ? (rpcName ?? '') : targetTable).toLowerCase();
  if (key.contains('sale')) return 'Sale';
  if (key.contains('settle') || key.contains('payment')) return 'Payment';
  if (key.contains('expense')) return 'Expense';
  if (key.contains('purchase')) return 'Purchase';
  if (key.contains('client')) return 'Client';
  if (key.contains('supplier')) return 'Supplier';
  if (key.contains('product') || key.contains('inventory')) return 'Product';
  if (key.contains('vehicle')) return 'Vehicle';
  if (key.contains('day_book')) return 'Day Book';
  return 'Change';
}

/// "Bill SAL-9", "Payment", ...
String _nameOf(SyncMutation j) => switch (askedIn(j)?.what) {
      'bill' => 'Bill ${jobPayload(j)['p_id'] ?? ''}',
      'void' => 'Cancelling bill ${jobPayload(j)['p_id'] ?? ''}',
      'removal' => 'Removing a payment',
      _ => syncJobTitle(j.action, j.targetTable, j.rpcName),
    };

double _amountOf(SyncMutation j) {
  final p = jobPayload(j);
  // p_amount of a stock change is a quantity.
  final n = j.rpcName == 'adjust_inventory_atomic' ? null : p['p_total_amount'] ?? p['p_amount'] ?? p['amount'];
  return n is num ? n.toDouble() : 0;
}

/// What the owner is told before [j] is discarded.
({String title, String message}) discardQuestion(SyncMutation j) {
  final what = askedIn(j)?.what;
  final amount = _amountOf(j);
  final head = amount > 0 ? '${Money.inrExact(amount)} · ${_when(j.createdAt)}\n\n' : '';
  const ask = 'We check with the server first.';
  switch (what) {
    case null:
      final name = syncJobTitle(j.action, j.targetTable, j.rpcName).toLowerCase();
      return (
        title: 'Discard this $name?',
        message: '${head}It will not be sent again. This cannot be undone.\n\n'
            'We cannot check this one with the server: it may already have been saved. '
            'Look at ${j.rpcName == 'adjust_inventory_atomic' ? 'the product\'s stock history' : 'the record'} before you enter it again.',
      );
    case 'void':
      return (
        title: 'Discard this cancelling?',
        message: 'Bill ${jobPayload(j)['p_id']} stays in your books as it is. If it must be cancelled, cancel it again.\n\n'
            '$ask If the bill is already cancelled, it stays cancelled.',
      );
    case 'removal':
      return (
        title: 'Discard this removal?',
        message: 'The payment stays in your books. If it must be removed, remove it again.\n\n'
            '$ask If the payment is already removed, it stays removed.',
      );
    default:
      final bill = what == 'bill';
      final thing = bill ? 'sale' : what;
      return (
        title: bill ? 'Discard bill ${jobPayload(j)['p_id']}?' : 'Discard this $what?',
        message: '${head}This $thing is not in your ${what == 'product' ? 'list' : 'books'}. If you discard it, it will not be recorded'
            '${bill ? ': no stock moves and the customer\'s account is not changed' : ''}.\n\n'
            'If the $thing was real, enter it again. This cannot be undone.\n\n'
            '$ask If it already has the $what, nothing is discarded.',
      );
  }
}

const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
String _when(DateTime d) {
  final l = d.toLocal();
  final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
  return '${l.day} ${_mon[l.month - 1]}, $h:${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'am' : 'pm'}';
}

/// "discarded 31 Dec, 10:05 am" and "Was refused: not enough stock", from the
/// note SyncService.discardJob leaves on the row.
({String when, String? why}) discardNote(SyncMutation j) {
  final m = RegExp(r'^Discarded by owner on (\S+?)\. Was refused: (.*)$', dotAll: true).firstMatch(j.lastError ?? '');
  final at = m == null ? null : DateTime.tryParse(m[1]!);
  if (m == null) return (when: 'taken out', why: j.lastError);
  final title = describeRefusal(m[2], rpcName: j.rpcName).title;
  return (when: at == null ? 'discarded' : 'discarded ${_when(at)}', why: 'Was refused: ${title.toLowerCase()}');
}

/// How many discarded ones the screen lists.
const kDiscardedShown = 20;

class SyncDiagnosticsScreen extends ConsumerStatefulWidget {
  const SyncDiagnosticsScreen({super.key});

  @override
  ConsumerState<SyncDiagnosticsScreen> createState() => _SyncDiagnosticsScreenState();
}

class _SyncDiagnosticsScreenState extends ConsumerState<SyncDiagnosticsScreen> {
  bool _busy = false;
  String? _statusMsg;
  late Future<(List<SyncMutation>, List<SyncMutation>)> _jobs = _load();

  void _reload() => setState(() {
        _jobs = _load();
      });

  Future<(List<SyncMutation>, List<SyncMutation>)> _load() async => (await _loadJobs(), await _loadDiscarded());

  /// The last ones discarded on this phone in this shop.
  Future<List<SyncMutation>> _loadDiscarded() async {
    final db = ref.read(databaseProvider);
    final shop = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    final rows = await (db.select(db.syncMutations)
          ..where((t) => t.status.equals(JobStatus.discarded))
          ..orderBy([(t) => drift.OrderingTerm(expression: t.id, mode: drift.OrderingMode.desc)])
          ..limit(200))
        .get();
    return rows.where((j) {
      final of = jobPayload(j)['p_tenant_id'] ?? jobPayload(j)['tenant_id'];
      return of == null || of == shop;
    }).take(kDiscardedShown).toList();
  }

  Future<List<SyncMutation>> _loadJobs() async {
    final db = ref.read(databaseProvider);
    return (db.select(db.syncMutations)
          ..where((t) => t.status.isIn(const ['PENDING', 'PROCESSING', 'FAILED']))
          ..orderBy([(t) => drift.OrderingTerm(expression: t.id, mode: drift.OrderingMode.desc)])
          ..limit(500))
        .get();
  }

  Future<void> _retryAll() async {
    setState(() { _busy = true; _statusMsg = null; });
    try {
      final svc = ref.read(syncServiceProvider);
      await svc.retryFailed();
      await svc.sync();
      if (mounted) setState(() => _statusMsg = 'Tried again.');
    } catch (e) {
      debugPrint('[sync diagnostics] retry all failed: $e');
      if (mounted) setState(() => _statusMsg = 'Could not retry. ($e)');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _reload();
      }
    }
  }

  Future<void> _retryOne(SyncMutation j) async {
    setState(() { _busy = true; _statusMsg = null; });
    try {
      final svc = ref.read(syncServiceProvider);
      await svc.retryJob(j.id);
      await svc.sync();
    } catch (e) {
      debugPrint('[sync diagnostics] retry ${j.id} failed: $e');
      if (mounted) setState(() => _statusMsg = 'Could not retry. ($e)');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _reload();
      }
    }
  }

  Future<void> _discard(SyncMutation j) async {
    final words = discardQuestion(j);
    final ok = await showBlDialog<bool>(
      context: context,
      title: words.title,
      message: words.message,
      actions: (ctx) => [
        Row(
          children: [
            Expanded(
              child: BlButton('Keep it',
                  kind: BlButtonKind.soft,
                  onTap: () => Navigator.pop(ctx, false)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BlButton('Discard',
                  kind: BlButtonKind.danger,
                  onTap: () => Navigator.pop(ctx, true)),
            ),
          ],
        ),
      ],
    );
    if (ok != true || !mounted) return;
    setState(() { _busy = true; _statusMsg = null; });
    try {
      await ref.read(syncServiceProvider).discardJob(j.id);
    } catch (e) {
      debugPrint('[sync diagnostics] discard ${j.id} failed: $e');
      if (mounted) setState(() => _statusMsg = 'Could not discard. ($e)');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _reload();
      }
    }
  }

  Future<void> _exportShare() async {
    setState(() { _busy = true; _statusMsg = null; });
    try {
      final jobs = await _loadJobs();
      final exportJson = {
        'exported_at': DateTime.now().toIso8601String(),
        'count': jobs.length,
        'jobs': jobs.map((j) => {
          'id': j.id,
          'target_table': j.targetTable,
          'action': j.action,
          'rpc_name': j.rpcName,
          'status': j.status,
          'attempts': j.attempts,
          'created_at': j.createdAt.toIso8601String(),
          'last_attempt_at': j.lastAttemptAt?.toIso8601String(),
          'last_error': j.lastError,
          'payload': jsonDecode(j.payload),
        }).toList(),
      };

      final dir = await getTemporaryDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final file = File('${dir.path}/sync_queue_$ts.json');
      await file.writeAsString(const JsonEncoder.withIndent('  ').convert(exportJson));

      await Share.shareXFiles(
        [XFile(file.path)],
        subject: 'bookledger sync queue export — ${jobs.length} jobs',
        text: 'Pending/failed sync queue from mobile device. '
              'Forward to admin for server-side replay.',
      );
      if (mounted) {
        setState(() => _statusMsg =
            'Exported ${jobs.length} change${jobs.length == 1 ? '' : 's'}.');
      }
    } catch (e) {
      debugPrint('[sync diagnostics] export failed: $e');
      if (mounted) setState(() => _statusMsg = 'Could not export. ($e)');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _small(String label, VoidCallback? onTap, {bool danger = false}) =>
      Semantics(
        button: true,
        enabled: onTap != null,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Opacity(
            opacity: onTap == null ? 0.5 : 1,
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: danger ? const Color(0xFFFEF2F2) : Bl.white,
                  borderRadius: BorderRadius.circular(999)),
              child: Text(label,
                  style: Bl.tight(13,
                      w: FontWeight.w600,
                      ls: 0,
                      c: danger ? Bl.redDeep : Bl.ink)),
            ),
          ),
        ),
      );

  Widget _discardedCard(SyncMutation j) {
    final note = discardNote(j);
    final amount = _amountOf(j);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(18)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_nameOf(j), style: Bl.tight(14, w: FontWeight.w600, c: Bl.ink3)),
                const SizedBox(height: 3),
                Text('${_when(j.createdAt)} · ${note.when}', style: Bl.inter(12, c: _grey, h: 1.4)),
                if (note.why != null) Text(note.why!, style: Bl.inter(12, c: _grey, h: 1.4)),
              ],
            ),
          ),
          if (amount > 0) Text(Money.inrExact(amount), style: Bl.tight(14, w: FontWeight.w600, c: Bl.ink3)),
        ],
      ),
    );
  }

  List<Widget> _discardedList(List<SyncMutation> gone) => gone.isEmpty
      ? const []
      : [
          const BlGroupHeader('Discarded on this phone'),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 0),
            child: Text('A note only. These are never sent.', style: Bl.inter(12.5, c: _grey)),
          ),
          for (final j in gone) _discardedCard(j),
        ];

  Widget _jobCard(SyncMutation j, bool online) {
    final failed = j.status == 'FAILED';
    final tint = failed ? const Color(0xFFFDE2E2) : const Color(0xFFFFF1C9);
    final ink = failed ? Bl.redDeep : const Color(0xFF8A5A00);
    final what = j.action == 'rpc'
        ? 'RPC: ${j.rpcName ?? '?'}'
        : '${j.action.toUpperCase()} ${j.targetTable}';
    final note = (j.lastError ?? '').trim().isNotEmpty
        ? j.lastError!.trim()
        : j.status == 'PROCESSING'
            ? 'Sending now.'
            : 'Waiting for internet.';
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: Bl.tile, borderRadius: BorderRadius.circular(18)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: tint, shape: BoxShape.circle),
                child: BlIcon(
                    failed ? '<path d="M12 6v7M12 17v.500"/>' : BlIcons.sync,
                    size: 16,
                    color: ink,
                    stroke: failed ? 2.6 : 2),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_nameOf(j),
                        style: Bl.tight(14.5, w: FontWeight.w600)),
                    const SizedBox(height: 1),
                    Text(
                        '$what · ${j.attempts} attempt${j.attempts == 1 ? '' : 's'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Bl.inter(12, c: _grey)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(note,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: Bl.inter(12.5,
                  w: FontWeight.w500, c: failed ? Bl.redDeep : Bl.ink3, h: 1.4)),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              // Only a change the server refused can be discarded. One that is
              // still waiting may already have been saved, so it is kept and
              // sent again.
              if (failed) ...[
                _small('Discard', _busy || !online ? null : () => _discard(j),
                    danger: true),
                const SizedBox(width: 8),
              ],
              _small('Retry', _busy ? null : () => _retryOne(j)),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final online = ref.watch(syncOnlineProvider).valueOrNull ?? true;
    // The list of discarded ones is this shop's: read again when the shop is known.
    ref.listen(tenantContextProvider.select((t) => t.valueOrNull?.tenantId), (_, _) => _reload());
    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Sync Diagnostics'),
            Expanded(
              child: FutureBuilder<(List<SyncMutation>, List<SyncMutation>)>(
                future: _jobs,
                builder: (context, snap) {
                  if (snap.hasError) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                            'Could not read the waiting changes. (${snap.error})',
                            textAlign: TextAlign.center,
                            style: Bl.inter(13.5, c: Bl.redDeep, h: 1.5)),
                      ),
                    );
                  }
                  if (!snap.hasData) {
                    return const Center(
                        child: CircularProgressIndicator(
                            color: Bl.amber, strokeWidth: 2));
                  }
                  final (jobs, gone) = snap.data!;
                  if (jobs.isEmpty && gone.isNotEmpty) {
                    return ListView(
                      padding: const EdgeInsets.only(bottom: 24),
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 8, 18, 6),
                          child: Text('Everything is synced', style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)),
                        ),
                        ..._discardedList(gone),
                      ],
                    );
                  }
                  if (jobs.isEmpty) {
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 64,
                            height: 64,
                            alignment: Alignment.center,
                            decoration: const BoxDecoration(
                                color: Color(0xFFE3F5EA),
                                shape: BoxShape.circle),
                            child: const BlIcon(BlIcons.check,
                                size: 28,
                                color: Color(0xFF17663A),
                                stroke: 2.6),
                          ),
                          const SizedBox(height: 14),
                          Text('Everything is synced',
                              style: Bl.tight(19,
                                  w: FontWeight.w700, ls: -0.02)),
                          const SizedBox(height: 6),
                          Text('No pending or failed jobs.',
                              style: Bl.inter(13.5, c: _grey)),
                          const SizedBox(height: 80),
                        ],
                      ),
                    );
                  }
                  return RefreshIndicator(
                    color: Bl.amber,
                    onRefresh: () async => _reload(),
                    child: ListView(
                      padding: const EdgeInsets.only(bottom: 24),
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Waiting to sync',
                                  style: Bl.inter(13,
                                      w: FontWeight.w500, c: Bl.body)),
                              const SizedBox(height: 6),
                              Text(
                                  '${jobs.length} change${jobs.length == 1 ? '' : 's'}',
                                  style: Bl.tight(36,
                                      w: FontWeight.w700,
                                      ls: -0.04,
                                      h: 1.05)),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
                          child: Row(
                            children: [
                              Expanded(
                                child: BlButton('Export and share',
                                    kind: BlButtonKind.soft,
                                    fontSize: 14,
                                    onTap: _busy ? null : _exportShare),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: BlButton('Retry all',
                                    loading: _busy,
                                    onTap: _busy ? null : _retryAll),
                              ),
                            ],
                          ),
                        ),
                        if (_statusMsg != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
                            child: Text(_statusMsg!,
                                style: Bl.inter(12.5, c: Bl.ink3)),
                          ),
                        if (!online)
                          Container(
                            margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                                color: const Color(0xFFEFEEEC), borderRadius: BorderRadius.circular(14)),
                            child: Text(
                                'No internet. Discard is off. Before a bill is discarded, the server must say it does not have it. It comes back when the internet does.',
                                style: Bl.inter(12.5, c: Bl.ink, h: 1.45)),
                          ),
                        BlGroupHeader('Changes', trailing: '${jobs.length}'),
                        for (final j in jobs) _jobCard(j, online),
                        ..._discardedList(gone),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
