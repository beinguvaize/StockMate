import 'package:mobile_app/core/database/database.dart' show Product;

/// One definition of "low stock" for the whole app.
///
/// There were three, and they disagreed on live data. On FUTURE DISPO's 69
/// products the dashboard said 10, the inventory screen said 12, and the rule
/// that honours each product's own threshold said 11 -- three screens, three
/// answers to one question:
///
///   * dashboard telemetry  `stock < 10`   (strictly less)
///   * inventory list       `stock <= 10`  (less or equal)
///   * inventory chip       `stock > 0 && stock <= 10`
///   * reports              `stock <= lowStockThreshold ?? 10`
///
/// The dashboard was also not obeying its own rule. It parsed stock with
/// `int.tryParse`, which returns null for "42.5", fell back to 0, and so
/// reported a FULL shelf as low stock. Exactly one product on that tenant has
/// a fractional quantity, which is why the badge read 11 where the rule
/// computes 10. Stock is a REAL column; it is parsed as a double here.
class StockLevels {
  StockLevels._();

  // Same rule as web src/lib/stockLevels.js (owner approved): a product is
  // low when its stock is at or below its OWN reorder level, 10 when it has
  // none. RAW materials and SERVICES are never low or out (web
  // lib/productTypes isStocked). The Drift products table carries both since
  // schema v7 (lowStockThreshold, productType).

  /// Used when a product carries no threshold of its own.
  static const double defaultThreshold = 10;

  /// The product's own reorder level from a row (any of web's spellings),
  /// or null when it has none.
  static double? ownReorderLevel(Map<String, dynamic> p) {
    for (final k in const [
      'reorderLevel', 'reorder_level', 'lowStockThreshold',
      'low_stock_threshold', 'minStock', 'min_stock',
    ]) {
      final v = p[k];
      if (v == null || (v is String && v.trim().isEmpty)) continue;
      final d = v is num ? v.toDouble() : double.tryParse('$v');
      if (d != null && d.isFinite) return d;
    }
    return null;
  }

  /// Something that can run out: not a RAW material, not a SERVICE.
  static bool isStocked(String? productType) {
    final t = (productType ?? '').trim().toUpperCase();
    return t != 'RAW' && t != 'SERVICE';
  }

  /// Labour, a repair, a tuition hour: priced, never counted.
  static bool isService(String? productType) =>
      (productType ?? '').trim().toUpperCase() == 'SERVICE';

  /// How much the till may put on a bill. A SERVICE is unlimited, as on the
  /// web till (InvoiceBuilder getAvailableStock returns Infinity) and on the
  /// server (process_sale's negative-stock guard skips services and a trigger
  /// drops their stock rows). Everything else is capped at its stock; RAW is
  /// NOT exempt here, matching web.
  static double sellable(double stock, {String? productType}) =>
      isService(productType) ? double.infinity : stock;

  /// Parses a stock value that may arrive as a double, an int, or a string
  /// from Supabase. Never silently becomes 0 for a fractional quantity.
  static double parse(Object? raw) {
    if (raw == null) return 0;
    if (raw is num) return raw.toDouble();
    return double.tryParse(raw.toString()) ?? 0;
  }

  /// Stock at or below 0. Pass [productType] to leave RAW / SERVICE out.
  static bool isOutOfStock(double stock, {String? productType}) =>
      isStocked(productType) && stock <= 0;

  /// On the shelf, but at or under the product's reorder level. Excludes
  /// zero, which is its own state and is counted separately.
  static bool isLow(double stock, {double? threshold, String? productType}) =>
      isStocked(productType) && stock > 0 && stock <= (threshold ?? defaultThreshold);

  /// Anything the shopkeeper has to do something about -- low OR out. This is
  /// what a single "Low stock" badge means when there is only one number.
  static bool needsRestock(double stock, {double? threshold, String? productType}) =>
      isStocked(productType) && stock <= (threshold ?? defaultThreshold);

  static bool isHealthy(double stock, {double? threshold, String? productType}) =>
      !needsRestock(stock, threshold: threshold, productType: productType);
}

/// The rule applied to a cached product: its own reorder level and type.
extension ProductStockLevel on Product {
  /// The level low stock is judged at: the product's own, else 10.
  double get reorderAt => lowStockThreshold ?? StockLevels.defaultThreshold;
  bool get stockOut => StockLevels.isOutOfStock(stock, productType: productType);
  bool get isService => StockLevels.isService(productType);
  /// The most this product can go on one bill (unlimited for a service).
  double get sellableQty => StockLevels.sellable(stock, productType: productType);
  /// The till greys it out: a non-service at or below 0 (web: `!isSvc && stock <= 0`).
  bool get unsellable => !isService && stock <= 0;
  bool get stockLow =>
      StockLevels.isLow(stock, threshold: lowStockThreshold, productType: productType);
  bool get stockNeedsRestock =>
      StockLevels.needsRestock(stock, threshold: lowStockThreshold, productType: productType);
}
