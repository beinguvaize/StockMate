import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:mobile_app/core/database/sync_errors.dart' show FailureKind, classifyFailure, requestNeverLeft;
import 'package:mobile_app/core/supabase/client.dart';

typedef BillSettingsRow = ({Object? settings});

/// The save went out and no answer came back: it may or may not have saved.
class MayHaveSaved extends TimeoutException {
  MayHaveSaved() : super('No answer came back, so it may or may not have saved. Check it before making a bill.');
}

/// Changes one receipt switch in business_profile.bill_settings, the shop's
/// GST mode, or its name and contact details.
///
/// The settings are one object the web's Printing page also writes, so the
/// newest copy is read first and only this key is changed: every other
/// choice (title, footer, paper width...) is kept. Saves run one after the
/// other, so two quick taps cannot undo each other.
class BillSettingsStore {
  final Future<BillSettingsRow?> Function(String tenantId) read;

  /// Returns whether a row was really changed.
  final Future<bool> Function(String tenantId, Map<String, dynamic> settings) write;

  /// The same for business_profile.tax_mode.
  final Future<bool> Function(String tenantId, String mode) writeTaxMode;

  /// The same for the columns "Edit business profile" shows, but returns the
  /// whole changed row, or null when none was.
  final Future<Map<String, dynamic>?> Function(String tenantId, Map<String, dynamic> columns) writeProfile;

  /// How long the server has to answer each step.
  final Duration limit;

  BillSettingsStore({required this.read, required this.write, required this.writeTaxMode, this.writeProfile = _updateRow, this.limit = const Duration(seconds: 15)});

  factory BillSettingsStore.server() => BillSettingsStore(
        read: (tenantId) async {
          final row = await supabase
              .from('business_profile')
              .select('bill_settings')
              .eq('tenant_id', tenantId)
              .maybeSingle();
          return row == null ? null : (settings: row['bill_settings']);
        },
        write: (tenantId, settings) => _update(tenantId, {'bill_settings': settings}),
        writeTaxMode: (tenantId, mode) => _update(tenantId, {'tax_mode': mode}),
      );

  static Future<bool> _update(String tenantId, Map<String, dynamic> columns) async {
    final rows = await supabase
        .from('business_profile')
        .update(columns)
        .eq('tenant_id', tenantId)
        .select('tenant_id');
    return rows.isNotEmpty;
  }

  static Future<Map<String, dynamic>?> _updateRow(String tenantId, Map<String, dynamic> columns) async {
    final rows = await supabase.from('business_profile').update(columns).eq('tenant_id', tenantId).select();
    return rows.firstOrNull;
  }

  Future<void> _last = Future.value();
  int _round = 0;

  /// Runs [work] after the saves before it. Once one gets no answer, the ones
  /// already waiting behind it are not sent: each would only wait as long.
  Future<T> _queue<T>(Future<T> Function() work) {
    final round = _round;
    final job = _last.then((_) async {
      if (round != _round) {
        throw StateError('Not sent: the change before it got no answer. Try it again.');
      }
      try {
        return await work();
      } on TimeoutException {
        _round++;
        rethrow;
      }
    });
    _last = job.then((_) {}, onError: (_) {}); // a failed save must not block the next
    return job;
  }

  /// Returns the settings as the server now holds them.
  Future<Map<String, dynamic>> setKey(String tenantId, String key, Object? value) {
    return _queue(() async {
      final BillSettingsRow? row;
      try {
        row = await read(tenantId).timeout(limit);
      } catch (e) {
        debugPrint('[settings] nothing sent, the read before it failed: $e');
        throw TimeoutException('Not saved: the server could not be reached. Check your internet and try again.');
      }
      if (row == null) throw StateError('Not saved: the shop profile could not be read.');
      final old = row.settings;
      // Anything but an object or nothing is not ours to replace.
      if (old != null && old is! Map) throw StateError('Not saved: the saved receipt settings could not be read.');
      final next = <String, dynamic>{...?(old as Map?)?.cast<String, dynamic>(), key: value};
      await _confirmed(write(tenantId, next));
      return next;
    });
  }

  /// How the shop's prices carry GST: INCLUSIVE, EXCLUSIVE or NONE.
  Future<void> setTaxMode(String tenantId, String mode) =>
      _queue(() => _confirmed(writeTaxMode(tenantId, mode)));

  /// The shop's name, GSTIN, address, phone, email and currency. Returns the
  /// profile as the server now holds it.
  Future<Map<String, dynamic>> setProfile(String tenantId, Map<String, dynamic> columns) => _queue(() async {
        Map<String, dynamic>? row;
        await _confirmed(writeProfile(tenantId, columns).then((r) => (row = r) != null));
        return row!;
      });

  /// A save counts only when the server says a row changed. A refused update
  /// comes back as no rows and no error. The raw reason goes to the log.
  Future<void> _confirmed(Future<bool> save) async {
    final bool saved;
    try {
      saved = await save.timeout(limit);
    } catch (e) {
      debugPrint('[settings] save failed: $e');
      if (requestNeverLeft(e)) {
        throw TimeoutException('Not saved: the server could not be reached. Check your internet and try again.');
      }
      throw switch (classifyFailure(e)) {
        FailureKind.transport => MayHaveSaved(),
        FailureKind.auth => StateError('Not saved: your sign-in has ended. Sign in again and retry.'),
        FailureKind.refused => StateError('Not saved: the server refused it.'),
      };
    }
    if (!saved) {
      throw StateError('Not saved: the server refused it. Only the owner can change this.');
    }
  }
}
