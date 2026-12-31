// The tab pill of the one sync control (boards phsync-02 / phsync-03): the
// same words as the Dashboard line, a small arrow, and every tap opens the
// sync sheet. Grey offline with nothing waiting, amber when something waits,
// red only for changes the server refused.

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/sync_control.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/features/settings/presentation/sync_sheet.dart';

final pendingSyncCountProvider = StreamProvider<int>((ref) {
  final svc = ref.watch(syncServiceProvider);
  return svc.watchPendingCount();
});

/// Reactive connectivity stream — yields the latest ConnectivityResult.
final connectivityProvider = StreamProvider<ConnectivityResult>((ref) async* {
  yield await Connectivity().checkConnectivity();
  yield* Connectivity().onConnectivityChanged;
});

class SyncStatusPill extends ConsumerWidget {
  const SyncStatusPill({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = watchSyncControl(ref);
    final tone = s.tone;
    return Semantics(
      button: true,
      label: '${s.pillText}. ${SyncStrings.openSync}',
      excludeSemantics: true,
      child: BlTap(
        onTap: () => SyncSheet.show(context),
        // The pill is small; the tap area is the full 48 of the top bar.
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
          child: Center(
            child: Container(
              key: const Key('sync-pill'),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: tone.pillBg,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SyncDot(s),
                  const SizedBox(width: 5),
                  Text(
                    s.pillText,
                    key: const Key('sync-pill-text'),
                    style: Bl.tight(11, w: FontWeight.w600, ls: 0, c: tone.pillText),
                  ),
                  const SizedBox(width: 3),
                  Opacity(
                    opacity: 0.75,
                    child: BlIcon(BlIcons.chevronDown, size: 11, color: tone.pillText, stroke: 2.4),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
