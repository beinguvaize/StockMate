import 'dart:async';

import 'package:mobile_app/core/supabase/client.dart';

typedef BillSettingsRow = ({Object? settings});

/// Changes one receipt switch in business_profile.bill_settings, or the
/// shop's GST mode.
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

  /// How long the server has to answer each step.
  final Duration limit;

  BillSettingsStore({required this.read, required this.write, required this.writeTaxMode, this.limit = const Duration(seconds: 15)});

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

  Future<void> _last = Future.value();

  /// Returns the settings as the server now holds them.
  Future<Map<String, dynamic>> setKey(String tenantId, String key, Object? value) {
    final job = _last.then((_) async {
      final row = await read(tenantId).timeout(limit,
          onTimeout: () => throw TimeoutException(
              'Not saved: the server did not answer in ${limit.inSeconds} seconds. Check your internet and try again.'));
      if (row == null) throw StateError('Not saved: the shop profile could not be read.');
      final old = row.settings;
      // Anything but an object or nothing is not ours to replace.
      if (old != null && old is! Map) throw StateError('Not saved: the saved receipt settings could not be read.');
      final next = <String, dynamic>{...?(old as Map?)?.cast<String, dynamic>(), key: value};
      await _confirmed(write(tenantId, next));
      return next;
    });
    _last = job.then((_) {}, onError: (_) {}); // a failed save must not block the next
    return job;
  }

  /// How the shop's prices carry GST: INCLUSIVE, EXCLUSIVE or NONE.
  Future<void> setTaxMode(String tenantId, String mode) {
    final job = _last.then((_) => _confirmed(writeTaxMode(tenantId, mode)));
    _last = job.catchError((_) {});
    return job;
  }

  /// A save counts only when the server says a row changed. A refused update
  /// comes back as no rows and no error.
  Future<void> _confirmed(Future<bool> save) async {
    final saved = await save.timeout(limit,
        onTimeout: () => throw TimeoutException(
            'The server did not answer in ${limit.inSeconds} seconds, so it may or may not have saved. Open this screen again with internet and check it before making a bill.'));
    if (!saved) {
      throw StateError('Not saved: the server refused it. Only the owner can change this.');
    }
  }
}
