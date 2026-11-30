import 'dart:async';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/backstop_pacer.dart';

/// A Random that always answers [value] from nextDouble.
class _FixedRandom implements Random {
  _FixedRandom(this.value);
  final double value;
  @override
  double nextDouble() => value;
  @override
  int nextInt(int max) => 0;
  @override
  bool nextBool() => false;
}

void main() {
  final t0 = DateTime(2026, 11, 29, 9);

  /// A pacer on fake time. [rounds] counts its full refreshes.
  ({BackstopPacer pacer, List<Duration> rounds}) make(FakeAsync async, {Random? random}) {
    final rounds = <Duration>[];
    final pacer = BackstopPacer(
      onTick: () => rounds.add(async.elapsed),
      random: random ?? Random(7),
      now: () => t0.add(async.elapsed),
    );
    return (pacer: pacer, rounds: rounds);
  }

  group('nextBackstopDelay', () {
    test('realtime up: 10 min ±20 %', () {
      expect(nextBackstopDelay(realtimeHealthy: true, random: _FixedRandom(0)),
          const Duration(minutes: 8));
      expect(nextBackstopDelay(realtimeHealthy: true, random: _FixedRandom(0.5)),
          const Duration(minutes: 10));
      expect(nextBackstopDelay(realtimeHealthy: true, random: _FixedRandom(0.999999)).inSeconds,
          lessThanOrEqualTo(720));
    });

    test('realtime down: 60 s ±20 %', () {
      expect(nextBackstopDelay(realtimeHealthy: false, random: _FixedRandom(0)),
          const Duration(seconds: 48));
      expect(nextBackstopDelay(realtimeHealthy: false, random: _FixedRandom(0.5)),
          const Duration(seconds: 60));
      expect(nextBackstopDelay(realtimeHealthy: false, random: _FixedRandom(0.999999)).inSeconds,
          lessThanOrEqualTo(72));
    });

    test('jitter stays inside the bounds and actually varies', () {
      final r = Random(42);
      final up = <int>{};
      for (var i = 0; i < 2000; i++) {
        final u = nextBackstopDelay(realtimeHealthy: true, random: r).inMilliseconds;
        final d = nextBackstopDelay(realtimeHealthy: false, random: r).inMilliseconds;
        expect(u, inInclusiveRange(480000, 720000));
        expect(d, inInclusiveRange(48000, 72000));
        up.add(u ~/ 10000);
      }
      expect(up.length, greaterThan(5), reason: 'phones must not sync in step');
    });
  });

  group('shouldRefreshOnResume', () {
    test('away under 30 s: no refresh; 30 s or more: refresh; never away: no', () {
      expect(shouldRefreshOnResume(null), isFalse);
      expect(shouldRefreshOnResume(const Duration(seconds: 29)), isFalse);
      expect(shouldRefreshOnResume(const Duration(seconds: 30)), isTrue);
      expect(shouldRefreshOnResume(const Duration(hours: 8)), isTrue);
    });
  });

  group('BackstopPacer', () {
    test('realtime up: ~10 min between rounds', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0.5));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        async.elapse(const Duration(minutes: 9, seconds: 59));
        expect(p.rounds, isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(p.rounds, [const Duration(minutes: 10)]);
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds.length, 2);
      });
    });

    test('realtime down: ~60 s between rounds', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0.5));
        p.pacer.start();
        async.elapse(const Duration(minutes: 5));
        expect(p.rounds.length, 5);
      });
    });

    test('a drop brings the next round forward to ~60 s', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0.5));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        async.elapse(const Duration(minutes: 1));
        p.pacer.setRealtimeHealthy(false);
        async.elapse(const Duration(seconds: 60));
        expect(p.rounds, [const Duration(minutes: 2)]);
      });
    });

    test('a reconnect after a drop catches up once, not again within 30 s', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0.5));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        async.elapse(const Duration(minutes: 1));
        p.pacer.setRealtimeHealthy(false);
        async.elapse(const Duration(seconds: 10));
        p.pacer.setRealtimeHealthy(true);
        expect(p.rounds.length, 1, reason: 'events in the gap may be lost');
        // A flapping channel does not hammer the server.
        p.pacer.setRealtimeHealthy(false);
        p.pacer.setRealtimeHealthy(true);
        expect(p.rounds.length, 1);
      });
    });

    test('background: no rounds at all', () {
      fakeAsync((async) {
        final p = make(async);
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        p.pacer.background();
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds, isEmpty);
        expect(p.pacer.isScheduled, isFalse);
        // Realtime flapping while backgrounded does not start rounds either.
        p.pacer.setRealtimeHealthy(false);
        p.pacer.setRealtimeHealthy(true);
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds, isEmpty);
      });
    });

    test('resume after under 30 s: no refresh; timed rounds pick up again', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0.5));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        p.pacer.background();
        async.elapse(const Duration(seconds: 29));
        expect(p.pacer.foreground(), isFalse);
        expect(p.pacer.isScheduled, isTrue);
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds.length, 1);
      });
    });

    test('resume after 30 s or more: one refresh, next timed round a full interval later', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0.5));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        p.pacer.background();
        async.elapse(const Duration(hours: 8));
        expect(p.pacer.foreground(), isTrue);
        // Calling it again (a second resumed event) does not refresh twice.
        expect(p.pacer.foreground(), isFalse);
        async.elapse(const Duration(minutes: 9, seconds: 59));
        expect(p.rounds, isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(p.rounds.length, 1);
      });
    });

    test('stop cancels everything', () {
      fakeAsync((async) {
        final p = make(async);
        p.pacer.start();
        p.pacer.stop();
        async.elapse(const Duration(hours: 1));
        expect(p.rounds, isEmpty);
      });
    });

    test('a failing round still schedules the next one, and the error is not swallowed', () {
      fakeAsync((async) {
        var calls = 0;
        final pacer = BackstopPacer(
          onTick: () {
            calls++;
            throw StateError('refresh failed');
          },
          random: _FixedRandom(0.5),
          now: () => t0.add(async.elapsed),
        );
        final errors = <Object>[];
        runZonedGuarded(pacer.start, (e, _) => errors.add(e));
        async.elapse(const Duration(seconds: 60));
        expect(errors.single, isA<StateError>(), reason: 'reaches the zone, as before');
        expect(pacer.isScheduled, isTrue);
        expect(calls, 1);
        async.elapse(const Duration(seconds: 60));
        expect(calls, 2);
      });
    });
  });

  group('request count, 10 idle minutes', () {
    // Before this change: Timer.periodic(60 s) => 10 full refreshes in 10 min,
    // foreground or not.
    // 1.7.38: 5 min ±20 % allowed up to 3. 1.7.41: 10 min ±20 % (8-12 min),
    // so the first round cannot come before minute 8 and the second before
    // minute 16: at most 1 in 10 minutes.
    test('foreground, realtime up: at most 1 full refresh (was 10, then 3)', () {
      for (final seed in List.generate(200, (i) => i)) {
        fakeAsync((async) {
          final p = make(async, random: Random(seed));
          p.pacer.start();
          p.pacer.setRealtimeHealthy(true);
          async.elapse(const Duration(minutes: 10));
          expect(p.rounds.length, lessThanOrEqualTo(1), reason: 'seed $seed');
        });
      }
    });

    test('foreground, worst-case jitter: exactly 1', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds, [const Duration(minutes: 8)]);
      });
    });

    test('one idle foreground hour, realtime up: 5 to 7 full refreshes (was 10-15)', () {
      for (final seed in List.generate(200, (i) => i)) {
        fakeAsync((async) {
          final p = make(async, random: Random(seed));
          p.pacer.start();
          p.pacer.setRealtimeHealthy(true);
          async.elapse(const Duration(hours: 1));
          expect(p.rounds.length, inInclusiveRange(5, 7), reason: 'seed $seed');
        });
      }
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        async.elapse(const Duration(hours: 1));
        expect(p.rounds.length, 7); // every 8 min at the lowest jitter
      });
    });

    test('backgrounded: 0 full refreshes (was 10)', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0));
        p.pacer.start();
        p.pacer.setRealtimeHealthy(true);
        p.pacer.background();
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds, isEmpty);
      });
    });

    test('realtime down, foreground: about one a minute, never more than 13', () {
      fakeAsync((async) {
        final p = make(async, random: _FixedRandom(0));
        p.pacer.start();
        async.elapse(const Duration(minutes: 10));
        expect(p.rounds.length, 12); // every 48 s at the lowest jitter
      });
    });
  });
}
