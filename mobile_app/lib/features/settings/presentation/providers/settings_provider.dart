import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart' show ProfileSource, kRegistrationPending;
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/data/profile_memory.dart';

/// Reads the shop's profile row; its own provider so a test can stand in.
final profileRowReaderProvider =
    Provider<Future<Map<String, dynamic>?> Function(String? tenantId)>((_) => (tenantId) {
          final query = supabase.from('business_profile').select();
          return (tenantId != null
                  ? query.eq('tenant_id', tenantId).maybeSingle()
                  : query.limit(1).maybeSingle())
              .timeout(const Duration(seconds: 15));
        });

final businessProfileProvider = FutureProvider<BusinessProfile?>((ref) async {
  final tenantId = ref.watch(tenantContextProvider).valueOrNull?.tenantId;
  final memory = ref.read(profileMemoryProvider);
  // Another shop's profile must not show while this one loads, or after it
  // fails: a provider keeps its previous value through both.
  final held = ref.state.valueOrNull;
  if (held != null && held.id != tenantId) {
    ref.state = const AsyncData(null);
    ref.state = const AsyncLoading();
  }

  // As in tenantProfileProvider: a read the shop or a newer read has overtaken
  // writes nothing.
  var live = true;
  ref.onDispose(() => live = false);
  bool current() =>
      live && ref.container.read(tenantContextProvider).valueOrNull?.tenantId == tenantId;

  Map<String, dynamic>? row;
  final started = memory.startRead();
  try {
    row = await ref.read(profileRowReaderProvider)(tenantId);
    if (!current()) return null;
    if (row != null && tenantId != null) row = memory.withConfirmed(tenantId, row, started);
    memory.readOk(tenantId, ProfileCopy.settings, started);
    if (row != null && tenantId != null) memory.keep(tenantId, row);
  } catch (e) {
    if (!current()) return null;
    // Keep what the screens already had; they read again when opened.
    debugPrint('[businessProfile] could not be read: $e');
    unawaited(memory.readFailed(tenantId, ProfileCopy.settings));
    row = memory.of(tenantId);
  }
  return row == null ? null : BusinessProfile.fromJson(row);
});

/// Reads both copies of the shop profile again: the one Settings shows and
/// the one New sale and the slip use. Returns once New sale's has settled, or
/// with [both] when the two have.
/// Takes the container, not a ref, because the screen that asked may be gone.
Future<void> refreshProfiles(ProviderContainer container, {bool both = false}) async {
  container.invalidate(businessProfileProvider);
  container.invalidate(tenantProfileProvider);
  // Read even when no screen shows it: it settles a doubt about the GST mode.
  final settings = container.read(businessProfileProvider.future);
  try {
    var p = await container.read(tenantProfileProvider.future);
    // This phone's own copy is not an answer yet.
    while (p?[kRegistrationPending] == ProfileSource.phone) {
      p = await container.read(tenantProfileProvider.future);
    }
  } catch (e) {
    debugPrint('[tenantProfile] could not be read again: $e');
  }
  if (both) await settings;
}
