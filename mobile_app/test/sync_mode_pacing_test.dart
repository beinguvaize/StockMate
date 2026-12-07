// How often the phone re-reads its lists for each sync_mode, on fake time,
// and that with Live locked no realtime connection is opened (so the "every
// 60 s while live updates are down" rule cannot apply).
//
// Rounds per idle foreground hour (each round re-reads the lists; see
// sync_round_requests_test.dart for what one round costs):
//   ten_minutes  5 to 7 (6 at the centre of the jitter)
//   hour         1 (0 or 1 inside any given hour, given ±20 %)
//   manual       0
//   live         5 to 7 with the socket up; ~60 while it is down (1.7.41)

import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/backstop_pacer.dart';
import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';

class FakeConnector implements RealtimeConnector {
  int opens = 0;
  int closes = 0;
  void Function(bool)? status;

  @override
  Object open(String tenantId, List<String> tables, void Function(String) onChange,
      void Function(bool) onStatus) {
    opens++;
    status = onStatus;
    return Object();
  }

  @override
  void close(Object handle) => closes++;
}

class _Mid implements Random {
  @override
  double nextDouble() => 0.5;
  @override
  int nextInt(int max) => 0;
  @override
  bool nextBool() => false;
}

void main() {
  final t0 = DateTime(2026, 11, 29, 9);

  int roundsIn(PacingPlan plan, Duration span, {Random? random, bool healthy = true}) {
    var n = 0;
    fakeAsync((async) {
      final p = BackstopPacer(
          onTick: () => n++,
          plan: plan,
          random: random ?? Random(3),
          now: () => t0.add(async.elapsed));
      p.start();
      p.setRealtimeHealthy(healthy);
      async.elapse(span);
      p.stop();
    });
    return n;
  }

  group('pacing per sync_mode, one idle foreground hour', () {
    test('ten_minutes: 6 at the centre, 5 to 7 with any jitter', () {
      expect(roundsIn(PacingPlan.tenMinutes, const Duration(hours: 1), random: _Mid()), 6);
      for (var seed = 0; seed < 50; seed++) {
        expect(roundsIn(PacingPlan.tenMinutes, const Duration(hours: 1), random: Random(seed)),
            inInclusiveRange(5, 7));
      }
    });

    test('hour: 1 at the centre; never more than 1 an hour', () {
      expect(roundsIn(PacingPlan.hour, const Duration(hours: 1), random: _Mid()), 1);
      for (var seed = 0; seed < 50; seed++) {
        final n = roundsIn(PacingPlan.hour, const Duration(hours: 10), random: Random(seed));
        expect(n, inInclusiveRange(8, 12)); // 48 to 72 min apart
      }
    });

    test('manual: none, ever', () {
      expect(roundsIn(PacingPlan.manual, const Duration(hours: 24)), 0);
    });

    test('no realtime in the timed modes: "realtime down" never brings rounds to 60 s', () {
      // The 1.7.41 rule would give ~60 rounds an hour here.
      expect(roundsIn(PacingPlan.tenMinutes, const Duration(hours: 1),
          random: _Mid(), healthy: false), 6);
      expect(roundsIn(PacingPlan.hour, const Duration(hours: 1),
          random: _Mid(), healthy: false), 1);
    });

    test('live (kept for later): ~6 with the socket up, ~60 while down', () {
      expect(roundsIn(PacingPlan.live, const Duration(hours: 1), random: _Mid()), 6);
      expect(roundsIn(PacingPlan.live, const Duration(hours: 1),
          random: _Mid(), healthy: false), 60);
    });

    test('background: no rounds in any mode', () {
      for (final plan in [PacingPlan.tenMinutes, PacingPlan.hour, PacingPlan.live]) {
        var n = 0;
        fakeAsync((async) {
          final p = BackstopPacer(onTick: () => n++, plan: plan, now: () => t0.add(async.elapsed));
          p.start();
          p.background();
          async.elapse(const Duration(hours: 5));
        });
        expect(n, 0);
      }
    });

    test('resume after 30 s away refreshes once; manual never does', () {
      fakeAsync((async) {
        for (final (plan, want) in [
          (PacingPlan.tenMinutes, true),
          (PacingPlan.hour, true),
          (PacingPlan.manual, false),
        ]) {
          final p = BackstopPacer(onTick: () {}, plan: plan, now: () => t0.add(async.elapsed));
          p.start();
          p.background();
          async.elapse(const Duration(seconds: 31));
          expect(p.foreground(), want, reason: '$plan');
          p.background();
          async.elapse(const Duration(seconds: 10));
          expect(p.foreground(), isFalse);
          p.stop();
        }
      });
    });

    test('pull-to-refresh pushes the next timed round a full interval out', () {
      fakeAsync((async) {
        var n = 0;
        final p = BackstopPacer(
            onTick: () => n++,
            plan: PacingPlan.tenMinutes,
            random: _Mid(),
            now: () => t0.add(async.elapsed));
        p.start();
        async.elapse(const Duration(minutes: 9));
        p.noteRound();
        async.elapse(const Duration(minutes: 9));
        expect(n, 0);
        async.elapse(const Duration(minutes: 1, seconds: 1));
        expect(n, 1);
      });
    });
  });

  group('RealtimeSync', () {
    var rounds = 0;
    (RealtimeSync, FakeConnector, ProviderContainer) make(FakeAsync async, {bool liveLocked = true}) {
      rounds = 0;
      final conn = FakeConnector();
      final p = Provider<RealtimeSync>((ref) => RealtimeSync(ref,
          connector: conn,
          random: _Mid(),
          now: () => t0.add(async.elapsed),
          liveLocked: liveLocked,
          onRound: () => rounds++));
      final c = ProviderContainer();
      return (c.read(p), conn, c);
    }

    test('defaults: no realtime connection is opened, rounds every 10 min', () {
      fakeAsync((async) {
        final (rt, conn, c) = make(async);
        rt.start('T1');
        expect(conn.opens, 0);
        expect(rt.hasRealtimeConnection, isFalse);
        expect(rt.mode, SyncMode.tenMinutes);
        async.elapse(const Duration(hours: 1));
        expect(rounds, 6);
        expect(rt.lastRefreshAt, t0.add(const Duration(hours: 1)));
        rt.stop();
        c.dispose();
      });
    });

    test('a stored live, locked: still no connection, runs as ten_minutes', () {
      fakeAsync((async) {
        final (rt, conn, c) = make(async);
        rt.start('T1');
        rt.applySyncMode(ShopSyncSettings.fromValues('live', null).syncMode);
        rt.applySyncMode(SyncMode.live);
        expect(conn.opens, 0);
        expect(rt.mode, SyncMode.tenMinutes);
        expect(rt.pacer.plan.realtime, isFalse);
        rt.stop();
        c.dispose();
      });
    });

    test('every mode while locked: zero connections over a day', () {
      fakeAsync((async) {
        final (rt, conn, c) = make(async);
        rt.start('T1');
        for (final m in SyncMode.values) {
          rt.applySyncMode(m);
          async.elapse(const Duration(hours: 6));
        }
        expect(conn.opens, 0);
        rt.stop();
        c.dispose();
      });
    });

    test('unlocked live opens one channel and keeps the 60 s rule; leaving live closes it', () {
      fakeAsync((async) {
        final (rt, conn, c) = make(async, liveLocked: false);
        rt.start('T1');
        rt.applySyncMode(SyncMode.live);
        expect(conn.opens, 1);
        expect(rt.hasRealtimeConnection, isTrue);
        conn.status!(true);
        expect(rt.pacer.realtimeHealthy, isTrue);
        conn.status!(false);
        expect(rt.nextRefreshAt!.difference(t0.add(async.elapsed)),
            lessThanOrEqualTo(const Duration(seconds: 72)));
        rt.applySyncMode(SyncMode.hour);
        expect(conn.closes, 1);
        expect(rt.hasRealtimeConnection, isFalse);
        rt.stop();
        c.dispose();
      });
    });

    test('manual: nothing scheduled; resume does not refresh', () {
      fakeAsync((async) {
        final (rt, conn, c) = make(async);
        rt.start('T1');
        rt.applySyncMode(SyncMode.manual);
        expect(rt.pacer.isScheduled, isFalse);
        rt.pause();
        async.elapse(const Duration(minutes: 5));
        expect(rt.resume(), isFalse);
        rt.stop();
        c.dispose();
      });
    });
  });
}
