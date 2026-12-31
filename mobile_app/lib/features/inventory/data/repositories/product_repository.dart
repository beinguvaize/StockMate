import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/delta_sync.dart' show DeltaStore;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/ids.dart' show newId;

/// Why a "Set to" was not done. Nothing was changed; the text is for the user.
class StockCountRefused implements Exception {
  final String message;
  const StockCountRefused(this.message);
  @override
  String toString() => message;
}

/// A product's stock as the server has it now, by the web's rule
/// (src/lib/stockCount.js): the sum of its balance rows, else the figure on
/// the product. Read only. Throws when it cannot be read.
Future<double> readStockFromServer(String tenantId, String productId) async {
  const wait = Duration(seconds: 6);
  final rows = await supabase
      .from('inventory_balances')
      .select('quantity')
      .eq('tenant_id', tenantId)
      .eq('product_id', productId)
      .timeout(wait);
  if (rows.isNotEmpty) {
    return rows.fold<double>(
        0, (sum, r) => sum + double.parse('${r['quantity']}'));
  }
  final product = await supabase
      .from('products')
      .select('stock')
      .eq('tenant_id', tenantId)
      .eq('id', productId)
      .single()
      .timeout(wait);
  return double.tryParse('${product['stock']}') ?? 0;
}

class ProductRepository {
  final AppDatabase db;
  final SyncService syncService;

  /// Where "Set to" reads the server's stock; a test hands in its own.
  final Future<double> Function(String tenantId, String productId)
      readServerStock;

  ProductRepository(
      {required this.db,
      required this.syncService,
      this.readServerStock = readStockFromServer});

  /// Fetch from cloud and cache locally. Uses the targeted
  /// pullProductsOnly so post-sale stock refreshes don't pay for a
  /// 22-table full pullSync round-trip.
  Future<void> fetchAndCacheProducts() async {
    try {
      await syncService.pullProductsOnly();
    } catch (e) {
      debugPrint('Pull products failed: $e');
    }
  }

  /// Optimistic local stock decrement — used right after a sale fires so
  /// the inventory tab reflects the new balance before the supabase
  /// round-trip lands. Server is the source of truth; the next
  /// fetchAndCacheProducts() overwrites with the authoritative value.
  Future<void> decrementLocalStock(List<({String productId, double qty})> items) async {
    for (final it in items) {
      try {
        final row = await (db.select(db.products)
              ..where((t) => t.id.equals(it.productId)))
            .getSingleOrNull();
        if (row == null) continue;
        final newStock = (row.stock - it.qty).clamp(0.0, double.infinity);
        await (db.update(db.products)..where((t) => t.id.equals(it.productId)))
            .write(ProductsCompanion(stock: Value(newStock)));
        // The server copy from before this sale must not put the old stock
        // back; only a newer one (after the sale) replaces it.
        await DeltaStore(db).markDirty(row.tenantId, 'products', it.productId);
      } catch (_) {/* best-effort */}
    }
  }

  /// Get products (local-first). Tenant-scoped so a session that pulled
  /// other tenants' rows in the past (e.g. global-admin switching
  /// workspaces) doesn't leak SKUs into the active tenant's inventory.
  Stream<List<Product>> watchProducts({String? tenantId}) {
    final q = db.select(db.products);
    if (tenantId != null) q.where((t) => t.tenantId.equals(tenantId));
    return q.watch();
  }

  Future<List<Product>> getCachedProducts({String? tenantId}) async {
    final q = db.select(db.products);
    if (tenantId != null) q.where((t) => t.tenantId.equals(tenantId));
    return await q.get();
  }

  /// Add a product with offline support
  Future<void> addProduct(Product product) async {
    // 1. Local Insert
    await db.into(db.products).insert(
          ProductsCompanion.insert(
            id: product.id,
            tenantId: product.tenantId,
            name: product.name,
            sku: Value(product.sku),
            category: Value(product.category),
            unit: Value(product.unit),
            costPrice: Value(product.costPrice),
            sellingPrice: Value(product.sellingPrice),
            stock: Value(product.stock),
            taxRate: Value(product.taxRate),
            cessRate: Value(product.cessRate),
            hsnCode: Value(product.hsnCode),
            image: Value(product.image),
          ),
          mode: InsertMode.insertOrReplace,
        );

    // 2. Sync Queue
    await syncService.queueMutation(
      targetTable: 'products',
      action: 'upsert',
      payload: {
        'id': product.id,
        'tenant_id': product.tenantId,
        'name': product.name,
        'sku': product.sku,
        'category': product.category,
        'unit': product.unit,
        'costPrice': product.costPrice,
        'sellingPrice': product.sellingPrice,
        'stock': product.stock,
        'taxRate': product.taxRate,
        'cess_rate': product.cessRate,
        'hsn_code': product.hsnCode,
        'image': product.image,
      },
    );
  }

  /// Delete a product with offline support.
  ///
  /// Server first, local second. The old order dropped the row locally and
  /// queued the delete unconditionally, so a delete the server refused — a
  /// soft delete is an UPDATE, and the products UPDATE policy now carries a
  /// role dimension — took the product off the screen and reported success.
  /// deleteOnlineOrQueue queues only a genuine connectivity failure and
  /// rethrows a server rejection, so the caller can say what the server said.
  Future<void> deleteProduct(String productId) async {
    await syncService.deleteOnlineOrQueue('products', productId);
    await (db.delete(db.products)..where((t) => t.id.equals(productId))).go();
  }

  /// Add (change > 0) or remove (change < 0) units. What the user typed is
  /// what is sent: the phone's own stock figure plays no part, so an old copy
  /// cannot change the difference. Offline it waits in the queue and is applied
  /// once (p_op_id). Returns true when it is waiting to be sent.
  Future<bool> adjustStock(String productId, double change,
      {String reason = 'Manual adjustment',
      double? unitCost,
      String? opId}) async {
    final row = await (db.select(db.products)
          ..where((t) => t.id.equals(productId)))
        .getSingleOrNull();
    if (row == null || change == 0) return false;
    return _sendAdjust(row, _to4(row.stock + change), change,
        reason: reason, unitCost: unitCost, opId: opId);
  }

  /// "Set to": the count is turned into a difference from the SERVER's stock,
  /// read just before. Throws [StockCountRefused] and changes nothing when that
  /// cannot be read, or when this phone still holds unsent work for the
  /// product (the server's figure does not include it yet). A difference is
  /// never worked out from the phone's own copy.
  Future<({bool queued, bool unchanged})> setStock(
      String productId, double count,
      {String reason = 'Manual adjustment',
      double? unitCost,
      String? opId}) async {
    final row = await (db.select(db.products)
          ..where((t) => t.id.equals(productId)))
        .getSingleOrNull();
    if (row == null) {
      throw const StockCountRefused('This product is not on this phone.');
    }
    if (await _hasUnsent(productId)) {
      throw const StockCountRefused(
          'This phone has a bill or change for this product that is not sent. '
          'Open the sync sheet (tap the sync status) and tap Sync now or Send '
          'now. If it was refused, retry or discard it under Sync '
          'diagnostics. Then set the count.');
    }
    final double server;
    try {
      server = await readServerStock(row.tenantId, productId);
    } catch (e) {
      debugPrint('[inventory] server stock read failed: $e');
      throw const StockCountRefused(
          'Could not read the current stock from the server. Set the count '
          'when there is a connection, or use the minus and plus buttons.');
    }
    final change = _to4(count - server);
    if (change == 0) {
      await (db.update(db.products)..where((t) => t.id.equals(productId)))
          .write(ProductsCompanion(stock: Value(count)));
      return (queued: false, unchanged: true);
    }
    final queued = await _sendAdjust(row, count, change,
        reason: reason, unitCost: unitCost, opId: opId);
    return (queued: queued, unchanged: false);
  }

  /// To 4 places: a sum of two decimals is not left with a long tail.
  static double _to4(double v) => (v * 1e4).round() / 1e4;

  Future<bool> _hasUnsent(String productId) async {
    final jobs = await (db.select(db.syncMutations)
          ..where((t) => t.status.isIn([...JobStatus.owed, JobStatus.failed])))
        .get();
    return jobs.any((j) => j.payload.contains('"$productId"'));
  }

  Future<bool> _sendAdjust(dynamic row, double localStock, double change,
      {required String reason, double? unitCost, String? opId}) async {
    final String productId = row.id;
    // Local update for instant UI
    await (db.update(db.products)..where((t) => t.id.equals(productId)))
        .write(ProductsCompanion(stock: Value(localStock)));
    await DeltaStore(db).markDirty(row.tenantId, 'products', productId);
    return syncService.rpcOnlineOrQueue('adjust_inventory_atomic', {
      'p_product_id': productId,
      'p_location_id': null,
      'p_amount': change,
      'p_reason': reason,
      'p_tenant_id': row.tenantId,
      'p_consume_batches': true,
      'p_unit_cost':
          (change > 0 && unitCost != null && unitCost > 0) ? unitCost : null,
      'p_op_id': opId ?? newAdjustOpId(),
    });
  }

  /// Save an edit with offline support. [changes] holds only what the user
  /// changed, by server column name. The rest of [product] is this phone's
  /// copy and may be old: sent along, it would undo what a sale, a purchase or
  /// another device has written to stock, cost, tax and the others since.
  Future<void> updateProduct(Product product, Map<String, dynamic> changes) async {
    if (changes.isEmpty) return;
    Value<T> of<T>(String column) =>
        changes.containsKey(column) ? Value(changes[column] as T) : const Value.absent();

    // 1. Local Update
    await (db.update(db.products)..where((t) => t.id.equals(product.id)))
        .write(ProductsCompanion(
      name: of('name'),
      sku: of('sku'),
      category: of('category'),
      unit: of('unit'),
      costPrice: of('costPrice'),
      sellingPrice: of('sellingPrice'),
      stock: of('stock'),
      taxRate: of('taxRate'),
      cessRate: of('cess_rate'),
      hsnCode: of('hsn_code'),
      image: of('image'),
    ));
    await DeltaStore(db).markDirty(product.tenantId, 'products', product.id);

    // 2. Sync Queue. An update, not an upsert: an upsert needs every required
    // column in it, which is the old copy again.
    await syncService.queueMutation(
      targetTable: 'products',
      action: 'update',
      payload: {'id': product.id, 'fields': changes},
    );
  }
}

/// A fresh op id for one stock adjustment (`p_op_id`): `ADJ-` + 64 random
/// bits (core/utils/ids.dart). Random, so two phones of one shop never share
/// one: the server keys it as `tenant:id`, and a clash would silently drop the
/// second adjustment. (The sync job's own row id counts up per phone, which is
/// why it is not used.)
String newAdjustOpId() => newId('ADJ');
