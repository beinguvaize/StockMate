import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/core/supabase/client.dart';

class BomModel {
  final String id;
  final String name;
  final String? finishedProductId;
  final double outputQty;

  const BomModel({required this.id, required this.name, this.finishedProductId, required this.outputQty});

  factory BomModel.fromJson(Map<String, dynamic> m) => BomModel(
        id: m['id'] as String,
        name: m['name'] as String? ?? '',
        finishedProductId: m['finished_product_id'] as String?,
        outputQty: (m['output_qty'] as num?)?.toDouble() ?? 1,
      );
}

class ProductionOrderModel {
  final String id;
  final String? bomId;
  final String? bomName;
  final double qty;
  final String status; // PLANNED, IN_PROGRESS, COMPLETED, CANCELLED
  final String? startDate;

  const ProductionOrderModel({
    required this.id,
    this.bomId,
    this.bomName,
    required this.qty,
    required this.status,
    this.startDate,
  });

  factory ProductionOrderModel.fromJson(Map<String, dynamic> m) => ProductionOrderModel(
        id: m['id'] as String,
        bomId: m['bom_id'] as String?,
        bomName: m['bom_name'] as String?,
        qty: (m['qty_produced'] as num?)?.toDouble() ?? 0,
        status: (m['status'] as String? ?? 'PLANNED').toUpperCase(),
        startDate: m['production_date'] as String?,
      );
}

final bomsProvider = FutureProvider<List<BomModel>>((ref) async {
  final ctx = await requireShop(ref, 'bomsProvider');
  // Rethrows a failure; a zero-row answer from a lapsed sign-in is not
  // shown as "nothing here yet" (shop_list.dart).
  return loadShopList<BomModel>(
    tag: 'bomsProvider',
    online: () async {
      final rows = await supabase
          .from('bom')
          .select('id, name, finished_product_id, output_qty')
          .eq('tenant_id', ctx.tenantId)
          .isFilter('deleted_at', null)
          .order('created_at', ascending: false);
      return (rows as List).map((r) => BomModel.fromJson(r as Map<String, dynamic>)).toList();
    },
  );
});

final productionOrdersProvider = FutureProvider<List<ProductionOrderModel>>((ref) async {
  final ctx = await requireShop(ref, 'productionOrdersProvider');
  // Rethrows a failure; a zero-row answer from a lapsed sign-in is not
  // shown as "nothing here yet" (shop_list.dart).
  return loadShopList<ProductionOrderModel>(
    tag: 'productionOrdersProvider',
    online: () async {
      final rows = await supabase
          .from('production_orders')
          // The table has no bom_name, qty or start_date. Asking for them made
          // Postgres reject the whole read (42703), so no order ever showed.
          // The name comes from the BOM list, matched on bom_id.
          .select('id, bom_id, qty_produced, status, production_date')
          .eq('tenant_id', ctx.tenantId)
          .isFilter('deleted_at', null)
          .order('created_at', ascending: false)
          .limit(100);
      return (rows as List).map((r) => ProductionOrderModel.fromJson(r as Map<String, dynamic>)).toList();
    },
  );
});
