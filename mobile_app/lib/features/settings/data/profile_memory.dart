import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/offline_context_cache.dart';

/// The last shop profile the server gave, for each shop.
///
/// A read that fails must not empty a screen that already had the answer, so
/// businessProfileProvider falls back to this.
class ProfileMemory {
  final Map<String, Map<String, dynamic>> _rows = {};

  /// The last read of either copy failed (Settings' own, and the one New sale
  /// and the slip use): a settings screen that opens reads both again.
  bool settingsMissed = false, saleMissed = false;
  bool get missed => settingsMissed || saleMissed;

  Map<String, dynamic>? of(String? tenantId) => _rows[tenantId];
  void keep(String tenantId, Map<String, dynamic> row) => _rows[tenantId] = row;

  /// Puts columns the server has just confirmed into what this phone holds:
  /// here, and in the saved copy New sale falls back to with no internet.
  Future<void> confirm(String tenantId, Map<String, dynamic> columns) async {
    final row = _rows[tenantId];
    if (row != null) _rows[tenantId] = {...row, ...columns};
    final saved = await OfflineContextCache.loadBusinessProfile(tenantId);
    if (saved != null) {
      await OfflineContextCache.saveBusinessProfile(tenantId, {...saved, ...columns});
    }
  }
}

final profileMemoryProvider = Provider((_) => ProfileMemory());
