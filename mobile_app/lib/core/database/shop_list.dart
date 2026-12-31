// "I could not get the list" must never be shown as "the list is empty".
//
// A real shop's Clients screen once read "₹0 to collect · 0 clients" and
// "Nobody owes you" while the shop had many clients, and a cashier added an
// existing client a second time. Three ways a list provider handed the screen
// an empty list as if it were the truth:
//
//   1. No shop context yet (the app just opened, or an auth blip):
//      `if (ctx == null) return [];`
//   2. The session lapsed for a moment, so the server's row security saw no
//      user and answered zero rows with no error.
//   3. Offline with nothing saved on the phone: an empty cache read as
//      "this shop has none".
//
// [requireShop] covers 1, [loadShopList] covers 2 and 3. Both throw instead of
// answering empty, so the screen keeps the last good list it had (Riverpod
// keeps the previous value on an error) or shows its own error state.

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// No shop is loaded yet (app opening, a sign-in blip, or signed out). The
/// list is not known; it is not empty.
class ShopNotReady implements Exception {
  const ShopNotReady();
  @override
  String toString() => 'Your shop has not loaded yet. Try again in a moment.';
}

/// The server's empty answer could not be trusted (the session had lapsed)
/// and nothing is saved on the phone. [reason] is shown in the error line.
class ShopListUnavailable implements Exception {
  const ShopListUnavailable(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

/// The shop context, or [ShopNotReady]. Watches the context, so the provider
/// re-runs by itself once the shop arrives: no endless spinner, and a
/// signed-out user gets an error state for the moment before the login screen
/// replaces this one, never a crash.
Future<TenantContext> requireShop(Ref ref, String tag) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) {
    debugPrint('[$tag] no shop context yet: list not loaded, not empty');
    throw const ShopNotReady();
  }
  return ctx;
}

/// True when the phone is signed in with a session that has not expired, so a
/// zero-row answer was read as this user and can be believed.
bool sessionLooksValid() {
  try {
    final s = Supabase.instance.client.auth.currentSession;
    return s != null && !s.isExpired;
  } catch (e) {
    debugPrint('[shop list] could not read the session: $e');
    return false;
  }
}

/// Loads a shop list without ever turning "could not tell" into "empty".
///
/// [online]: the server read (may itself use the delta sync).
/// [held]: a copy the phone trusts as COMPLETE (the delta sync's held copy);
///   an empty held list is a real answer.
/// [cache]: the Drift cache; an empty cache means "nothing saved", unknown.
///
/// - Rows online: shown.
/// - Zero rows online: believed only when [sessionValid] says the session is
///   good (a genuinely new shop shows its normal empty state). Otherwise the
///   held copy or a non-empty cache is kept; with neither, an error.
/// - Online failed: the held copy, else a non-empty cache, else the original
///   error is rethrown.
Future<List<T>> loadShopList<T>({
  required String tag,
  required Future<List<T>> Function() online,
  Future<List<T>?> Function()? held,
  Future<List<T>> Function()? cache,
  bool Function() sessionValid = sessionLooksValid,
}) async {
  Future<List<T>?> saved() async {
    try {
      final h = await held?.call();
      if (h != null) return h;
      final c = await cache?.call();
      if (c != null && c.isNotEmpty) return c;
    } catch (e) {
      debugPrint('[$tag] the copy saved on this phone could not be read: $e');
    }
    return null;
  }

  List<T> rows;
  try {
    rows = await online();
  } catch (e) {
    final kept = await saved();
    if (kept != null) {
      debugPrint('[$tag] online failed, showing ${kept.length} saved rows: $e');
      return kept;
    }
    debugPrint('[$tag] online failed and nothing is saved on this phone: $e');
    // The original error, so the screen's error state and the support codes
    // (error_codes.dart) still see what really happened.
    rethrow;
  }
  if (rows.isNotEmpty) return rows;
  if (sessionValid()) return rows;

  final kept = await saved();
  if (kept != null) {
    debugPrint('[$tag] server answered no rows while the session is not valid; '
        'keeping ${kept.length} saved rows');
    return kept;
  }
  debugPrint('[$tag] server answered no rows while the session is not valid; '
      'nothing saved, so this is not shown as empty');
  throw const ShopListUnavailable('the sign-in had lapsed, so the empty answer '
      'could not be trusted');
}
