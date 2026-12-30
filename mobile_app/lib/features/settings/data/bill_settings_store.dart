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

  BillSettingsStore({required this.read, required this.write});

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
      final row = await read(tenantId);
      if (row == null) throw StateError('The shop profile could not be read.');
      final old = row.settings;
      // Anything but an object or nothing is not ours to replace.
      if (old != null && old is! Map) throw StateError('The saved receipt settings could not be read.');
      final next = <String, dynamic>{...?(old as Map?)?.cast<String, dynamic>(), key: value};
      if (!await write(tenantId, next)) {
        throw StateError('The server did not save it. You may not have permission.');
      }
    });
    _last = job.catchError((_) {}); // a failed save must not block the next
    return job;
  }
}
