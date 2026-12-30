import 'dart:async';

import 'package:mobile_app/core/supabase/client.dart';

typedef BillSettingsRow = ({Object? settings});

/// Changes one receipt switch in business_profile.bill_settings.
///
/// The settings are one object the web's Printing page also writes, so the
/// newest copy is read first and only this key is changed: every other
/// choice (title, footer, paper width...) is kept. Saves run one after the
/// other, so two quick taps cannot undo each other.
class BillSettingsStore {
  final Future<BillSettingsRow?> Function(String tenantId) read;

  /// Returns whether a row was really changed.
  final Future<bool> Function(String tenantId, Map<String, dynamic> settings) write;

  /// How long the server has to answer each step.
  final Duration limit;

  BillSettingsStore({required this.read, required this.write, this.limit = const Duration(seconds: 15)});

  factory BillSettingsStore.server() => BillSettingsStore(
        read: (tenantId) async {
          final row = await supabase
              .from('business_profile')
              .select('bill_settings')
              .eq('tenant_id', tenantId)
              .maybeSingle();
          return row == null ? null : (settings: row['bill_settings']);
        },
        write: (tenantId, settings) async {
          final rows = await supabase
              .from('business_profile')
              .update({'bill_settings': settings})
              .eq('tenant_id', tenantId)
              .select('tenant_id');
          return rows.isNotEmpty;
        },
      );

  Future<void> _last = Future.value();

  Future<void> setKey(String tenantId, String key, Object? value) {
    final job = _last.then((_) async {
      final row = await read(tenantId).timeout(limit,
          onTimeout: () => throw TimeoutException(
              'Not saved: the server did not answer in ${limit.inSeconds} seconds. Check your internet and try again.'));
      if (row == null) throw StateError('Not saved: the shop profile could not be read.');
      final old = row.settings;
      // Anything but an object or nothing is not ours to replace.
      if (old != null && old is! Map) throw StateError('Not saved: the saved receipt settings could not be read.');
      final next = <String, dynamic>{...?(old as Map?)?.cast<String, dynamic>(), key: value};
      final saved = await write(tenantId, next).timeout(limit,
          onTimeout: () => throw TimeoutException(
              'The server did not answer in ${limit.inSeconds} seconds, so it may or may not have saved. Check the switch before trying again.'));
      if (!saved) {
        throw StateError('Not saved: the server refused it. Only the owner can change this.');
      }
    });
    _last = job.catchError((_) {}); // a failed save must not block the next
    return job;
  }
}
