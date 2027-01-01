import 'package:mobile_app/core/sync/discard_check.dart';

/// The server as Discard asks it: a signed-out or other-shop sign-in sees no
/// rows and gets no error, like the real one.
class FakeServerLook implements ServerLook {
  FakeServerLook({this.signedInTo = 'T1'});
  String? signedInTo;
  Object? fail;
  final tables = <String, List<Map<String, dynamic>>>{
    for (final t in ['sales', 'client_payments', 'purchases', 'expenses', 'products']) t: [{'id': 'OLD', 'tenant_id': 'T1'}],
  };
  final asked = <String>[];

  /// Runs while the server is being asked for a row by its id.
  Future<void> Function()? onRow;

  @override
  Future<String?> shop() async {
    if (fail != null) throw fail!;
    return signedInTo;
  }

  @override
  Future<Map<String, dynamic>?> row(String table, String shop, [String? id]) async {
    asked.add(id == null ? table : '$table $id');
    if (id != null) await onRow?.call();
    if (fail != null) throw fail!;
    if (signedInTo != shop) return null;
    return tables[table]!.where((r) => r['tenant_id'] == shop && (id == null || r['id'] == id)).firstOrNull;
  }
}
