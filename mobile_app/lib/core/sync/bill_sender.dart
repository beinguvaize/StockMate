// When waiting bills are sent (send_bills_mode).
//
//   at_once      nothing waits: every sale goes the moment it is made, as in
//                1.7.41. Switching to at_once sends anything still waiting.
//   ten_minutes  a send every 10 min / hour (±10 %), only while the app is in
//   hour         the foreground; coming back after the time ran out sends at
//                once; a cold start with a bill older than the interval too.
//   end_of_day   only when someone taps Send now, or at Close Day / sign-out
//                (they ask first and send; see [sendAllOrThrow]).
//
// A send releases the waiting bills in order (SyncService.flushWaitingBills).
// Uses dart:async timers and an injected clock, so tests drive it with
// fake_async.

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

class BillSender extends ChangeNotifier {
  BillSender(this.sync,
      {Random? random, DateTime Function()? now, this.intervalFor = sendInterval})
      : _random = random ?? Random(),
        _now = now ?? DateTime.now;

  /// The send interval per mode ([sendInterval]; tests shrink it).
  final Duration? Function(SendBillsMode) intervalFor;

  final SyncService sync;
  final Random _random;
  final DateTime Function() _now;

  static const double jitter = 0.1;

  SendBillsMode _mode = kDefaultSendBillsMode;
  Timer? _timer;
  DateTime? _nextSendAt;
  DateTime? _lastSentAt;
  bool _foreground = true;
  bool _started = false;
  int _pending = 0;
  StreamSubscription<int>? _countSub;
  Future<FlushResult>? _flushing;
  FlushResult? _lastResult;

  SendBillsMode get mode => _mode;

  /// When the timer will next send (null: no timer in this mode, or the app
  /// is in the background).
  DateTime? get nextSendAt => _nextSendAt;

  /// When a send last delivered at least one bill.
  DateTime? get lastSentAt => _lastSentAt;

  /// Bills waiting on this phone (kept current from the outbox).
  int get pendingBillCount => _pending;

  /// The last send's outcome (null before the first).
  FlushResult? get lastResult => _lastResult;

  bool get isSending => _flushing != null;

  /// Begin: watch the count, schedule, and send a bill already overdue
  /// (the app was killed while bills waited).
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _countSub = sync.watchWaitingBillCount().listen((n) {
      if (n == _pending) return;
      _pending = n;
      notifyListeners();
    });
    _pending = await sync.waitingBillCount();
    await _sendIfOverdue();
    _schedule();
    notifyListeners();
  }

  Future<void> _sendIfOverdue() async {
    final interval = intervalFor(_mode);
    if (interval == null) return;
    final bills = await sync.waitingBills();
    if (bills.isEmpty) return;
    if (_now().difference(bills.first.createdAt) >= interval) await flushNow();
  }

  /// The shop's send_bills_mode. Takes effect at once.
  void setMode(SendBillsMode mode) {
    if (mode == _mode) return;
    _mode = mode;
    sync.sendBillsMode = mode;
    if (mode == SendBillsMode.atOnce) {
      // Nothing may wait in at_once: send what is left from the old mode.
      unawaited(flushNow());
    }
    _schedule();
    notifyListeners();
  }

  /// Send every waiting bill now ("Send now", and the timer). Waits for the
  /// result. Concurrent calls share one send.
  Future<FlushResult> flushNow() {
    final running = _flushing;
    if (running != null) return running;
    final f = _flush();
    _flushing = f;
    notifyListeners();
    return f;
  }

  Future<FlushResult> _flush() async {
    try {
      final r = await sync.flushWaitingBills();
      _lastResult = r;
      if (r.sent > 0) _lastSentAt = _now();
      debugPrint('[bills] sent: $r');
      return r;
    } catch (e) {
      debugPrint('[bills] send failed: $e');
      rethrow;
    } finally {
      _flushing = null;
      _pending = await sync.waitingBillCount();
      _schedule();
      notifyListeners();
    }
  }

  /// Close Day, sign-out, shop switch: every bill must be on the server
  /// first. Throws [BillNotSentException] with the reason when not.
  Future<void> sendAllOrThrow() async {
    await flushNow();
    await sync.ensureAllBillsSent();
  }

  void background() {
    if (!_foreground) return;
    _foreground = false;
    _timer?.cancel();
    _timer = null;
    // nextSendAt is kept: coming back after it passed sends at once.
  }

  void foreground() {
    if (_foreground) return;
    _foreground = true;
    final due = _nextSendAt;
    if (intervalFor(_mode) != null && due != null && !_now().isBefore(due)) {
      unawaited(flushNow());
      return;
    }
    _schedule(keepDue: true);
  }

  Duration _delay(Duration base) {
    final f = 1 - jitter + 2 * jitter * _random.nextDouble();
    return Duration(milliseconds: (base.inMilliseconds * f).round());
  }

  void _schedule({bool keepDue = false}) {
    _timer?.cancel();
    _timer = null;
    final interval = intervalFor(_mode);
    if (interval == null || !_started) {
      _nextSendAt = null;
      return;
    }
    final due = keepDue && _nextSendAt != null ? _nextSendAt! : _now().add(_delay(interval));
    _nextSendAt = due;
    if (!_foreground) return;
    final wait = due.difference(_now());
    _timer = Timer(wait.isNegative ? Duration.zero : wait, () {
      _timer = null;
      unawaited(flushNow().catchError((_) => const FlushResult()));
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _countSub?.cancel();
    super.dispose();
  }
}

final billSenderProvider = ChangeNotifierProvider<BillSender>((ref) {
  final s = BillSender(ref.watch(syncServiceProvider));
  ref.listen<AsyncValue<ShopSyncSettings>>(shopSyncSettingsProvider, (_, next) {
    final v = next.valueOrNull;
    if (v != null) s.setMode(v.sendBillsMode);
  }, fireImmediately: true);
  unawaited(s.start());
  return s;
});
