// The shop's "Text style" choice, read once for the whole app.
//
// Stored in the free-form `settings` table under key 'text_style' (value
// 'proper' | 'upper' | 'as_typed'), the same row the web app writes from
// Settings > Business. A shop with no row is Proper Case. The phone only
// reads it: changing it here needs a drawn screen first.
//
// Save paths read [ShopTextStyle.current] synchronously, so the value put
// into a row or an offline queue entry is already cased.

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/text_case.dart';

const textStyleKey = 'text_style';
String _cacheKey(String tenantId) => 'bl_text_style:$tenantId';

class ShopTextStyle {
  ShopTextStyle._();

  static String current = 'proper';

  /// A name-like value in the shop's style.
  static String apply(String text) => applyTextStyle(text, current);
}

/// A name-like value in the shop's style (shorthand for save paths).
String caseName(String text) => ShopTextStyle.apply(text);

/// Loads the style for the open shop: the cached copy first (offline start),
/// then the server row. A failed read is logged and keeps the cached or
/// default value; casing must never block a screen.
final shopTextStyleProvider = FutureProvider<String>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) {
    ShopTextStyle.current = 'proper';
    return 'proper';
  }
  final tenantId = ctx.tenantId;
  SharedPreferences? prefs;
  try {
    prefs = await SharedPreferences.getInstance();
    ShopTextStyle.current = normalizeTextStyle(prefs.getString(_cacheKey(tenantId)));
  } catch (e) {
    debugPrint('[textStyle] cache read failed: $e');
  }
  try {
    final row = await supabase
        .from('settings')
        .select('value')
        .eq('key', textStyleKey)
        .eq('tenant_id', tenantId)
        .maybeSingle()
        .timeout(const Duration(seconds: 15));
    final style = normalizeTextStyle(row?['value']);
    ShopTextStyle.current = style;
    await prefs?.setString(_cacheKey(tenantId), style);
  } catch (e) {
    debugPrint('[textStyle] could not read the shop text style; '
        'keeping ${ShopTextStyle.current}: $e');
  }
  return ShopTextStyle.current;
});
