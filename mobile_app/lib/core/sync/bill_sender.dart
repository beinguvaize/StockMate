// When waiting bills are sent (send_bills_mode).
//
//   at_once      nothing waits: every sale goes the moment it is made, as in
//                1.7.41. A bill still held from an earlier setting is handed
//                to the ordinary queue, which sends it when the phone can
//                reach the server (reconnect, start, the next sync) and never
//                holds it again. Only bills of the open shop, and only when
//                that shop's own setting was read as at_once.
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
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/auth/tenant_provider.dart' show tenantContextProvider;
import 'package:mobile_app/core/database/database.dart' show SyncMutation, SyncMutationsCompanion;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

class BillSender extends ChangeNotifier {
  BillSender(this.sync,
      {Random? random,
      DateTime Function()? now,
      this.intervalFor = sendInterval,
      this.atOnceShop = _noShop})
      : _random = random ?? Random(),
        _now = now ?? DateTime.now;

  /// The send interval per mode ([sendInterval]; tests shrink it).
  final Duration? Function(SendBillsMode) intervalFor;

  /// The open shop's id when its Send my bills is known to be At once, else
  /// null. [mode] alone cannot say: it is at_once until the setting is read,
  /// and the last shop's for a moment when another one is opened.
  final Future<String?> Function() atOnceShop;
  static Future<String?> _noShop() async => null;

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

  bool get isSending => _flushing != null || _sendingHeld;

  /// Begin: watch the count, schedule, and send a bill already overdue
  /// (the app was killed while bills waited).
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _countSub = sync.watchWaitingBillCount().listen((n) {
      if (n > 0) _sendHeldAtOnce();
      if (n == _pending) return;
      _pending = n;
      notifyListeners();
    });
    _pending = await sync.waitingBillCount();
    await _sendHeldAtOnce();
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
    if (mode == _mode) {
      // Read again, or another shop: its held bills may go now.
      _sendHeldAtOnce();
      return;
    }
    _mode = mode;
    sync.sendBillsMode = mode;
    // Nothing may wait in at_once: send what is left from the old mode.
    _sendHeldAtOnce();
    _schedule();
    notifyListeners();
  }

  bool _disposed = false;
  bool _sendingHeld = false;
  bool _heldAgain = false;
  Future<void>? _heldRun;

  /// At once: the open shop's held bills become ordinary owed jobs, in one
  /// write, each keeping its place, its id and what follows it. From then on
  /// the queue's own rules send them, also after a restart. flushWaitingBills
  /// is not used: it holds a bill again when it could not be delivered.
  Future<void> _sendHeldAtOnce() {
    if (_mode != SendBillsMode.atOnce || _disposed) return Future.value();
    _heldAgain = true;
    return _heldRun ??= () async {
      try {
        while (_heldAgain && !_disposed) {
          _heldAgain = false;
          await _releaseHeld();
        }
      } catch (e) {
        debugPrint('[bills] held bills not handed on: $e');
      } finally {
        _heldRun = null;
        if (_sendingHeld) {
          _sendingHeld = false;
          if (!_disposed) notifyListeners();
        }
      }
    }();
  }

  Future<void> _releaseHeld() async {
    final shop = await atOnceShop();
    // A send under way puts back what it could not deliver; it calls again.
    if (shop == null || _mode != SendBillsMode.atOnce || _flushing != null) return;
    final db = sync.db;
    final released = await db.transaction(() async {
      final held = await (db.select(db.syncMutations)
            ..where((t) =>
                t.targetTable.equals(SyncService.kWaitingSaleTable) &
                t.status.isIn(JobStatus.owed)))
          .get();
      final ids = [for (final j in held) if (_shopOf(j) == shop) j.id];
      if (ids.isEmpty) return 0;
      return (db.update(db.syncMutations)
            ..where((t) =>
                t.id.isIn(ids) & t.targetTable.equals(SyncService.kWaitingSaleTable)))
          .write(const SyncMutationsCompanion(targetTable: Value(SyncService.kSaleTable)));
    });
    if (released == 0) return;
    debugPrint('[bills] at once: $released held, now in the queue');
    _sendingHeld = true;
    if (!_disposed) notifyListeners();
    await sync.sync(force: true);
  }

  static String? _shopOf(SyncMutation job) {
    try {
      return (jsonDecode(job.payload) as Map)['p_tenant_id']?.toString();
    } catch (_) {
      return null;
    }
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
      if (_pending > 0) _sendHeldAtOnce(); // set to At once meanwhile
      _schedule();
      if (!_disposed) notifyListeners();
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
    _disposed = true;
    _timer?.cancel();
    _countSub?.cancel();
    super.dispose();
  }
}

final billSenderProvider = ChangeNotifierProvider<BillSender>((ref) {
  final s = BillSender(ref.watch(syncServiceProvider), atOnceShop: () async {
    final shop = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    return shop != null && await sendsAtOnce(shop) ? shop : null;
  });
  ref.listen<AsyncValue<ShopSyncSettings>>(shopSyncSettingsProvider, (_, next) {
    final v = next.valueOrNull;
    if (v != null) s.setMode(v.sendBillsMode);
  }, fireImmediately: true);
  unawaited(s.start());
  return s;
});
