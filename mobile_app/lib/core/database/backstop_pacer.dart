// When the phone re-downloads its lists on its own (the "backstop").
//
// Realtime can miss events (cellular networks drop the websocket), so the app
// periodically re-reads every list in full. That used to happen every 60 s,
// foreground or not, and one phone left open overnight was enough to stall the
// smallest database. The pacing now:
//   realtime connected: every ~10 min     realtime down: every ~60 s
//   both jittered ±20 % so phones do not refresh in step
//   no rounds while the app is not in the foreground
//   coming back: one refresh, skipped when away for under 30 s
//
// That is the Live plan ([PacingPlan.live]). Since 1.7.42 the shop picks a
// sync mode (sync_modes.dart) and Live is locked, so the phone normally runs
// a plan with NO realtime connection: a round every 10 min or every hour
// (±20 %), or none at all (manual: pull-to-refresh only). Without realtime
// there is nothing to be "down", so the 60 s rule does not apply.
//
// Pure timing only: what a round does is the caller's [onTick]. Uses plain
// dart:async timers, so tests drive it with fake_async.

import 'dart:async';
import 'dart:math';

/// How the pacer runs for one sync mode.
class PacingPlan {
  const PacingPlan({
    required this.realtime,
    required this.interval,
    required this.downInterval,
    required this.refreshOnResume,
  });

  /// Whether the phone holds a realtime connection at all.
  final bool realtime;

  /// Between rounds (realtime connected, or no realtime). Null: no timed
  /// rounds.
  final Duration? interval;

  /// Between rounds while realtime is down. Only meaningful with [realtime].
  final Duration? downInterval;

  /// One refresh on coming back after 30 s or more away.
  final bool refreshOnResume;

  static const live = PacingPlan(
      realtime: true,
      interval: Duration(minutes: 10),
      downInterval: Duration(seconds: 60),
      refreshOnResume: true);
  static const tenMinutes = PacingPlan(
      realtime: false,
      interval: Duration(minutes: 10),
      downInterval: null,
      refreshOnResume: true);
  static const hour = PacingPlan(
      realtime: false,
      interval: Duration(hours: 1),
      downInterval: null,
      refreshOnResume: true);
  static const manual = PacingPlan(
      realtime: false, interval: null, downInterval: null, refreshOnResume: false);
}

Duration _jittered(Duration base, Random random) {
  final factor = 1 - BackstopPacer.jitter + 2 * BackstopPacer.jitter * random.nextDouble();
  return Duration(milliseconds: (base.inMilliseconds * factor).round());
}

/// How long until the next backstop round (the Live plan).
Duration nextBackstopDelay({required bool realtimeHealthy, required Random random}) =>
    _jittered(
        realtimeHealthy ? BackstopPacer.healthyInterval : BackstopPacer.downInterval,
        random);

/// How long until the next round under [plan], or null for none.
Duration? nextRoundDelay(PacingPlan plan,
    {required bool realtimeHealthy, required Random random}) {
  final base = plan.realtime && !realtimeHealthy ? plan.downInterval : plan.interval;
  return base == null ? null : _jittered(base, random);
}

/// Whether coming back to the app should refresh. [away] null: the app was
/// never away, so no.
bool shouldRefreshOnResume(Duration? away) =>
    away != null && away >= BackstopPacer.resumeQuietFor;

class BackstopPacer {
  BackstopPacer({
    required this.onTick,
    Random? random,
    DateTime Function()? now,
    PacingPlan plan = PacingPlan.live,
  })  : _random = random ?? Random(),
        _now = now ?? DateTime.now,
        _plan = plan;

  static const Duration healthyInterval = Duration(minutes: 10);
  static const Duration downInterval = Duration(seconds: 60);
  static const double jitter = 0.2;

  /// Away for less than this: coming back does not refresh.
  static const Duration resumeQuietFor = Duration(seconds: 30);

  /// One round: re-read the lists. Errors stay the caller's (the providers
  /// show them as they always have).
  final void Function() onTick;
  final Random _random;
  final DateTime Function() _now;

  Timer?    _timer;
  DateTime? _dueAt;
  bool      _running = false;
  bool      _foreground = true;
  bool      _healthy = false;
  bool      _everHealthy = false;
  DateTime? _awaySince;
  DateTime? _lastRound;

  PacingPlan _plan;
  PacingPlan get plan => _plan;

  /// When the next timed round is due (null: none scheduled).
  DateTime? get nextRoundAt => _dueAt;

  /// When the last round (or counted resume refresh) ran.
  DateTime? get lastRoundAt => _lastRound;

  /// Switch plans (the shop changed its sync mode). Reschedules from now.
  void setPlan(PacingPlan plan) {
    if (identical(plan, _plan)) return;
    _plan = plan;
    _healthy = false;
    _everHealthy = false;
    _schedule();
  }

  /// A round ran outside the timer (pull-to-refresh): the next timed one is
  /// a full interval away.
  void noteRound() {
    _lastRound = _now();
    _schedule();
  }

  bool get isScheduled => _timer != null;
  bool get realtimeHealthy => _healthy;
  bool get inForeground => _foreground;

  /// A shop's channel opened. Realtime counts as down until it reports
  /// subscribed.
  void start() {
    _running = true;
    _healthy = false;
    _everHealthy = false;
    _schedule();
  }

  void stop() {
    _running = false;
    _healthy = false;
    _everHealthy = false;
    _cancel();
  }

  /// The realtime channel's state changed.
  ///  - first connect: nothing was missed; the next round moves out to ~10 min.
  ///  - reconnect after a drop: events in the gap may be lost, so one
  ///    catch-up round now (unless one ran in the last 30 s).
  ///  - drop: the next round is brought forward to ~60 s, never pushed back.
  void setRealtimeHealthy(bool healthy) {
    // No realtime in this plan: there is nothing to be up or down.
    if (!_plan.realtime) return;
    if (healthy == _healthy) return;
    final firstConnect = healthy && !_everHealthy;
    final reconnect = healthy && _everHealthy;
    _healthy = healthy;
    _everHealthy = _everHealthy || healthy;
    if (!_running || !_foreground) return;
    if (reconnect && !_roundedWithin(resumeQuietFor)) {
      _round();
      return;
    }
    _schedule(onlyIfSooner: !firstConnect);
  }

  /// The app left the foreground (inactive, hidden or paused): no rounds.
  void background() {
    if (!_foreground) return;
    _foreground = false;
    _awaySince = _now();
    _cancel();
  }

  /// The app is back in the foreground. Returns whether the caller should run
  /// its one resume refresh (away 30 s or more). When it returns true, that
  /// refresh counts as this pacer's round: the next timed one is a full
  /// interval away.
  bool foreground() {
    if (_foreground) return false;
    _foreground = true;
    final since = _awaySince;
    _awaySince = null;
    final refresh = _plan.refreshOnResume &&
        shouldRefreshOnResume(since == null ? null : _now().difference(since));
    if (refresh) _lastRound = _now();
    if (_running) _schedule();
    return refresh;
  }

  bool _roundedWithin(Duration d) {
    final last = _lastRound;
    return last != null && _now().difference(last) < d;
  }

  void _round() {
    _lastRound = _now();
    _timer = null;
    _dueAt = null;
    try {
      onTick();
    } finally {
      _schedule();
    }
  }

  /// [onlyIfSooner]: a health change only ever brings the round forward, so a
  /// flapping channel cannot keep pushing it back.
  void _schedule({bool onlyIfSooner = false}) {
    if (!_running || !_foreground) {
      _cancel();
      return;
    }
    final d = nextRoundDelay(_plan, realtimeHealthy: _healthy, random: _random);
    if (d == null) {
      _cancel();
      return;
    }
    final due = _now().add(d);
    if (onlyIfSooner && _timer != null && _dueAt != null && !due.isBefore(_dueAt!)) {
      return;
    }
    _cancel();
    _dueAt = due;
    _timer = Timer(d, _round);
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
    _dueAt = null;
  }
}
