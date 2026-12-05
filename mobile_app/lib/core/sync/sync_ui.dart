// What the screens read of the two sync settings, and the one confirm that
// stands between waiting bills and a sign-out or a Close Day (sync-12).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:mobile_app/core/time/shop_time.dart';

/// Ticks once a minute so "N min ago" / "sends in M min" stay true.
final minuteTickProvider = StreamProvider<DateTime>((ref) async* {
  yield DateTime.now();
  yield* Stream.periodic(const Duration(minutes: 1), (_) => DateTime.now());
});

/// Sale ids waiting on this phone (send_bills_mode).
final waitingBillIdsProvider = StreamProvider<Set<String>>((ref) {
  final svc = ref.watch(syncServiceProvider);
  return svc
      .watchWaitingBillCount()
      .asyncMap((_) async => {for (final b in await svc.waitingBills()) b.saleId});
});

/// When the lists were last brought in.
final lastRefreshProvider = StreamProvider<DateTime?>((ref) {
  final n = ref.watch(realtimeSyncProvider).lastRefresh;
  final c = StreamController<DateTime?>();
  void push() => c.add(n.value);
  n.addListener(push);
  push();
  ref.onDispose(() {
    n.removeListener(push);
    c.close();
  });
  return c.stream;
});

/// Whole minutes from [now] to [at], never negative.
int minutesUntil(DateTime at, DateTime now) {
  final d = at.difference(now);
  return d.isNegative ? 0 : (d.inSeconds / 60).ceil();
}

/// Whole minutes since [at].
int minutesSince(DateTime at, DateTime now) {
  final d = now.difference(at);
  return d.isNegative ? 0 : d.inMinutes;
}

String _oldestLabel(DateTime t, DateTime now) {
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final mm = t.minute.toString().padLeft(2, '0');
  final ampm = t.hour < 12 ? 'am' : 'pm';
  final today = t.year == now.year && t.month == now.month && t.day == now.day;
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${today ? 'Today' : '${t.day} ${months[t.month - 1]}'}, $h:$mm $ampm';
}

enum LeaveReason { signOut, closeDay }

/// sync-12. With bills waiting, asks before signing out / closing the day.
/// Not now: returns false (stay signed in / day stays open). Send now: sends
/// every bill; true only when all are confirmed sent, otherwise the reason
/// is shown and false is returned. No bills waiting: true, no dialog.
Future<bool> confirmBillsSentBeforeLeaving(BuildContext context, WidgetRef ref,
    {LeaveReason reason = LeaveReason.signOut}) async {
  final svc = ref.read(syncServiceProvider);
  final bills = await svc.waitingBills();
  if (bills.isEmpty) return true;
  if (!context.mounted) return false;
  final total = bills.fold<double>(0, (s, b) => s + b.total);
  final now = shopNow();
  final send = await showBlCustomDialog<bool>(
    context: context,
    builder: (ctx) => SendBillsConfirm(
      count: bills.length,
      total: total,
      oldest: _oldestLabel(toShopTime(bills.first.createdAt), now),
      reason: reason,
    ),
  );
  if (send != true || !context.mounted) return false;
  try {
    await ref.read(billSenderProvider).sendAllOrThrow();
    return true;
  } on BillNotSentException catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        key: const Key('bills-not-sent'),
        content: Text(e.reason),
        duration: const Duration(seconds: 6),
      ));
    }
    return false;
  }
}

/// Sign out, but never with bills silently left unsent (sync-12).
Future<void> signOutWithBillCheck(BuildContext context, WidgetRef ref) async {
  if (!await confirmBillsSentBeforeLeaving(context, ref)) return;
  await supabase.auth.signOut();
}

/// The confirm's body, as drawn.
class SendBillsConfirm extends StatelessWidget {
  const SendBillsConfirm({
    super.key,
    required this.count,
    required this.total,
    required this.oldest,
    this.reason = LeaveReason.signOut,
  });

  final int count;
  final double total;
  final String oldest;
  final LeaveReason reason;

  static const _amberText = Color(0xFFB86A0A);
  static const _upIcon = '<path d="M12 19V5M6 11l6-6 6 6"/>';

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Expanded(
              child: Text(k,
                  style: Bl.inter(13.5, w: FontWeight.w500, c: const Color(0xFF6E737A)))),
          Text(v, style: Bl.tight(14, w: FontWeight.w600)),
        ]),
      );

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 48,
              height: 48,
              alignment: Alignment.center,
              decoration: const BoxDecoration(color: Color(0xFFFFF1DC), shape: BoxShape.circle),
              child: const BlIcon(_upIcon, size: 22, color: _amberText),
            ),
          ),
          const SizedBox(height: 10),
          Text(SyncStrings.notSentTitle(count),
              textAlign: TextAlign.center,
              style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)),
          const SizedBox(height: 6),
          Text(
              reason == LeaveReason.signOut
                  ? SyncStrings.notSentBodySignOut
                  : SyncStrings.notSentBodyCloseDay,
              textAlign: TextAlign.center,
              style: Bl.inter(13, c: const Color(0xFF7A8088), h: 1.45)),
          Container(
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(12)),
            child: Column(children: [
              _kv(SyncStrings.billsWaitingLabel, '$count · ${Money.inr(total)}'),
              _kv(SyncStrings.oldest, oldest),
            ]),
          ),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(
              child: BlButton(SyncStrings.notNow,
                  key: const Key('bills-not-now'),
                  kind: BlButtonKind.soft,
                  onTap: () => Navigator.pop(context, false)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: BlButton(SyncStrings.sendNow,
                  key: const Key('bills-send-now'),
                  onTap: () => Navigator.pop(context, true)),
            ),
          ]),
        ],
      );
}
