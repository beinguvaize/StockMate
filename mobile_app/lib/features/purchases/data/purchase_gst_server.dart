/// Does the server have the purchase-bill rules of 20270163? Sets
/// PurchaseGstPayload.serverReady.
///
/// Probed as the web does: read purchases.prices_include_gst. The last
/// definite answer is kept on the phone, so a phone that starts offline
/// builds the same call it built last time. A call is queued with the
/// parameters it was built with and replays unchanged:
///   built before the switch: today's names only, which the new
///     process_purchase still accepts (its two new parameters default);
///   built after: the new names, which only the new server has. The server
///     does not go back, so these only ever meet the new server.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

const _prefsKey = 'purchase_bill_gst_server_v1';

Future<bool?> probePurchaseGstServer() async {
  SharedPreferences? prefs;
  try {
    prefs = await SharedPreferences.getInstance();
    final cached = prefs.getBool(_prefsKey);
    if (cached != null && PurchaseGstPayload.serverReady == null) {
      PurchaseGstPayload.serverReady = cached;
    }
  } catch (e) {
    debugPrint('[purchaseGst] saved server answer unreadable: $e');
  }

  bool? answer;
  try {
    await supabase
        .from('purchases')
        .select('prices_include_gst')
        .limit(1)
        .timeout(const Duration(seconds: 8));
    answer = serverHasBillGst(errored: false);
  } on PostgrestException catch (e) {
    answer = serverHasBillGst(errored: true, code: e.code, message: e.message);
    if (answer == null) debugPrint('[purchaseGst] probe not conclusive: $e');
  } catch (e) {
    debugPrint('[purchaseGst] probe failed (offline?): $e');
  }

  if (answer != null) {
    PurchaseGstPayload.serverReady = answer;
    try {
      await prefs?.setBool(_prefsKey, answer);
    } catch (e) {
      debugPrint('[purchaseGst] server answer not saved: $e');
    }
  }
  return PurchaseGstPayload.serverReady;
}

/// Watched by the purchase screens so they rebuild once the answer is in.
final purchaseGstServerProvider =
    FutureProvider<bool?>((ref) => probePurchaseGstServer());
