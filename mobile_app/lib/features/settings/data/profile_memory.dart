import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The two copies of the shop profile this app reads: Settings' own, and the
/// one New sale and the slip use.
enum ProfileCopy { settings, sale }

/// What this phone knows about each shop's profile: the last row the server
/// gave, whether the last read failed, and whether the GST mode is in doubt.
///
/// Everything is kept per shop, so one shop's answer never speaks for another.
class ProfileMemory extends ChangeNotifier {
  final Map<String, Map<String, dynamic>> _rows = {};
  final Set<(String, ProfileCopy)> _missed = {};

  /// Copies not read since a GST save that may or may not have been taken.
  final Map<String, Set<ProfileCopy>> _unsure = {};
  final Map<String, int> _unsureAt = {};

  /// Shops whose profile the server has given New sale since the app started.
  final Set<String> _served = {};

  /// Shops whose New sale has no profile to go by: the read failed with
  /// nothing saved on the phone, or is taking long.
  final Set<String> _nothing = {};
  int _clock = 0;

  /// A read that fails must not empty a screen that already had the answer,
  /// so businessProfileProvider falls back to this.
  Map<String, dynamic>? of(String? tenantId) => _rows[tenantId];
  void keep(String tenantId, Map<String, dynamic> row) => _rows[tenantId] = row;

  /// The last read of [copy] (either one when null) failed: a settings screen
  /// that opens reads again.
  bool missed(String? tenantId, [ProfileCopy? copy]) =>
      _missed.any((m) => m.$1 == (tenantId ?? '') && (copy == null || m.$2 == copy));

  /// New sale goes by the copy saved on this phone, and the last read for a
  /// newer one failed.
  bool onlySavedCopy(String? tenantId) =>
      missed(tenantId, ProfileCopy.sale) && !_served.contains(tenantId ?? '');

  /// Taken before a read starts and handed back to [readOk]: only a read that
  /// began after the doubt can settle it. [ofShop]: the shop being read, or
  /// whose profile is being saved and comes back with the answer.
  int startRead([String? ofShop]) {
    final at = ++_clock;
    if (ofShop != null) _lastAsked[ofShop] = at;
    return at;
  }

  /// When each shop's profile was last asked for, by a read or a save.
  final Map<String, int> _lastAsked = {};

  /// A read or a save of this shop began after [startedAt]: it knows better
  /// than a row asked for then, whether it has landed yet or not.
  bool askedSince(String tenantId, int startedAt) => (_lastAsked[tenantId] ?? 0) > startedAt;

  void readOk(String? tenantId, ProfileCopy copy, int startedAt) {
    final id = tenantId ?? '';
    _missed.remove((id, copy));
    if (copy == ProfileCopy.sale) {
      _nothing.remove(id);
      _served.add(id);
    }
    final unsure = _unsure[id];
    if (unsure == null) {
      // A doubt from before a restart: what New sale reads is right again.
      if (copy == ProfileCopy.sale) _mark(id, false);
    } else if (startedAt > _unsureAt[id]!) {
      unsure.remove(copy);
      if (unsure.isEmpty) {
        _unsure.remove(id);
        _mark(id, false);
      }
    }
    notifyListeners();
  }

  /// A row the server has just sent, for both copies to take in place of a read
  /// of their own. Only while [handOut] runs, and once each: a copy asked for
  /// again meanwhile is read. The row may lack columns.
  final Map<String, ({Map<String, dynamic> row, int startedAt, Set<ProfileCopy> left})> _given = {};
  ({Map<String, dynamic> row, int startedAt})? takeGiven(String? tenantId, ProfileCopy copy) {
    final given = _given[tenantId];
    return given != null && given.left.remove(copy) ? (row: given.row, startedAt: given.startedAt) : null;
  }

  /// [startedAt]: from [startRead], before the row was asked for.
  Future<void> handOut(String tenantId, Map<String, dynamic> row, int startedAt, Future<void> Function() take) async {
    final mine = _given[tenantId] = (row: row, startedAt: startedAt, left: {...ProfileCopy.values});
    try {
      await take().timeout(const Duration(seconds: 5), onTimeout: () {});
    } finally {
      if (identical(_given[tenantId], mine)) _given.remove(tenantId);
    }
  }

  /// [nothing]: New sale is left with no profile for this shop.
  Future<void> readFailed(String? tenantId, ProfileCopy copy, {bool nothing = false}) async {
    final id = tenantId ?? '';
    _missed.add((id, copy));
    if (copy == ProfileCopy.sale) nothing ? _nothing.add(id) : _nothing.remove(id);
    notifyListeners();
    // The app may have been closed while the GST mode was in doubt.
    if (_unsure[id] == null && await _marked(id) && _missed.contains((id, copy))) unsure(id);
  }

  /// The read is taking long and New sale has nothing to go by meanwhile.
  void noProfile(String tenantId) {
    if (_nothing.add(tenantId)) notifyListeners();
  }

  /// A GST save may or may not have been taken. Stands until both copies have
  /// been read from the server again, also over a restart.
  void unsure(String tenantId) {
    _unsure[tenantId] = {...ProfileCopy.values};
    _unsureAt[tenantId] = ++_clock;
    _mark(tenantId, true);
    notifyListeners();
  }

  /// The line to keep on screen for this shop, if any. Short: it must fit two
  /// lines on the smallest phone.
  ///
  /// [online]: with no internet a saved copy is all there can be, so nothing is
  /// said about it. With internet it is said until a read works.
  String? notice(String? tenantId, {bool online = false}) =>
      _unsure.containsKey(tenantId) || (online && !_nothing.contains(tenantId) && onlySavedCopy(tenantId))
      ? 'GST setting may have changed. Check before billing.'
      : _nothing.contains(tenantId)
          ? 'GST setting not loaded. Bills add GST. Check first.'
          : null;

  /// Columns the server confirmed, each with when, and when it was sent.
  final Map<String, Map<String, ({int at, int sentAt, Object? saved})>> _confirmed = {};

  /// [row] from a read begun at [startedAt], with every column saved since then:
  /// that read may have left the server before the save.
  Map<String, dynamic> withConfirmed(String tenantId, Map<String, dynamic> row, int startedAt) => {
        ...row,
        for (final MapEntry(:key, :value) in (_confirmed[tenantId] ?? const {}).entries)
          if (value.at > startedAt) key: value.saved,
      };

  /// Puts columns the server has just confirmed into what this phone holds:
  /// here, and in the saved copy New sale falls back to with no internet.
  ///
  /// [sentAt]: from [startRead], before the save was sent. A column a save sent
  /// later has confirmed already keeps that one's value.
  Future<void> confirm(String tenantId, Map<String, dynamic> saved, {int? sentAt}) async {
    final at = ++_clock, sent = sentAt ?? at;
    final confirmed = _confirmed[tenantId] ??= {};
    final columns = {
      for (final MapEntry(:key, :value) in saved.entries)
        if ((confirmed[key]?.sentAt ?? 0) <= sent) key: value,
    };
    confirmed.addAll(columns.map((k, v) => MapEntry(k, (at: at, sentAt: sent, saved: v))));
    final row = _rows[tenantId];
    if (row != null) _rows[tenantId] = {...row, ...columns};
    final kept = await OfflineContextCache.loadBusinessProfile(tenantId);
    if (kept != null) {
      await OfflineContextCache.saveBusinessProfile(tenantId, {...kept, ...columns});
    }
  }

  static String _key(String tenantId) => 'settings.gst_unsure.$tenantId';

  static Future<bool> _marked(String tenantId) async {
    try {
      return (await SharedPreferences.getInstance()).containsKey(_key(tenantId));
    } catch (e) {
      debugPrint('[profileMemory] could not read the GST mark: $e');
      return false;
    }
  }

  static Future<void> _mark(String tenantId, bool on) async {
    try {
      final p = await SharedPreferences.getInstance();
      if (on) {
        await p.setBool(_key(tenantId), true);
      } else if (p.containsKey(_key(tenantId))) {
        await p.remove(_key(tenantId));
      }
    } catch (e) {
      debugPrint('[profileMemory] could not keep the GST mark: $e');
    }
  }
}

final profileMemoryProvider = ChangeNotifierProvider((_) => ProfileMemory());
