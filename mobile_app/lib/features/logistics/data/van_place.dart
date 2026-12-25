import 'package:supabase_flutter/supabase_flutter.dart';

/// The id of the stock place of [vehicleId], or null when it has none.
///
/// A van made before 20270281 can have two. Every screen takes the oldest, then
/// by id, as the web does: a load and its retry go on the same one, and the
/// stock shown is of that one.
Future<String?> readVanPlace(SupabaseClient supabase, String vehicleId, {String? tenantId}) async {
  var q = supabase
      .from('inventory_locations')
      .select('id').isFilter('deleted_at', null)
      .eq('type', 'VEHICLE')
      .eq('reference_id', vehicleId);
  if (tenantId != null) q = q.eq('tenant_id', tenantId);
  final rows = await q.order('created_at', ascending: true).order('id', ascending: true).limit(1);
  return rows.isEmpty ? null : rows.first['id'].toString();
}

/// Vehicle id to place id, from rows read oldest first.
Map<String, String> firstPlaceByVan(Iterable<dynamic> rows) {
  final places = <String, String>{};
  for (final l in rows) {
    if (l['reference_id'] != null) places.putIfAbsent('${l['reference_id']}', () => '${l['id']}');
  }
  return places;
}
