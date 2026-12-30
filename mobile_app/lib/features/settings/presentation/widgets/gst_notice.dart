import 'dart:async';
import 'dart:math' as math;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/offline_guard.dart' show SafeMomentObserver, billingScreensOpen;
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart' show tenantProfileProvider;
import 'package:mobile_app/features/settings/data/profile_memory.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';

/// Keeps a line above the whole app, New sale and its checkout included, while
/// this shop's GST setting is in doubt or not loaded. Only a read the server
/// answers takes it away.
///
/// It sits in MaterialApp.builder. The tree keeps one shape with and without
/// the line, so showing it never rebuilds the screens below.
class GstNotice extends ConsumerStatefulWidget {
  final Widget child;
  const GstNotice({super.key, required this.child});

  @override
  ConsumerState<GstNotice> createState() => _GstNoticeState();
}

class _GstNoticeState extends ConsumerState<GstNotice> {
  static const _roomNeeded = 480.0;
  bool _reading = false;

  /// Something happened that makes another read worth trying.
  bool _again = false;
  int _screens = billingScreensOpen.value, _popups = SafeMomentObserver.popupsOpen.value;

  @override
  void initState() {
    super.initState();
    billingScreensOpen.addListener(_opened);
    SafeMomentObserver.popupsOpen.addListener(_opened);
  }

  @override
  void dispose() {
    billingScreensOpen.removeListener(_opened);
    SafeMomentObserver.popupsOpen.removeListener(_opened);
    super.dispose();
  }

  /// New sale opened, or a sheet over it (the checkout is one).
  void _opened() {
    final screens = billingScreensOpen.value, popups = SafeMomentObserver.popupsOpen.value;
    final more = screens > _screens || (screens > 0 && popups > _popups);
    _screens = screens;
    _popups = popups;
    if (more) _tryAgain();
  }

  /// Reads New sale's profile once more if the last read failed. One that is
  /// still running is waited for. Nothing is read after a read that worked, and
  /// nothing on a timer.
  void _tryAgain() {
    _again = true;
    // Opening is told while the tree is being built.
    scheduleMicrotask(_readIfFailed);
  }

  void _readIfFailed() {
    if (!mounted || !_again || ref.read(tenantProfileProvider).isLoading) return;
    _again = false;
    final shop = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    if (shop != null && ref.read(profileMemoryProvider).missed(shop, ProfileCopy.sale)) {
      ref.invalidate(tenantProfileProvider);
    }
  }

  Object? _mode;

  /// The checkout reads the GST mode when it draws and is not told when it
  /// changes, while the bill is saved with the mode of that moment. So a mode
  /// that changes under an open New sale draws everything below again: what is
  /// shown is what is saved. It happens once for each change.
  void _followMode(Object? mode) {
    if (mode == _mode) return;
    _mode = mode;
    if (billingScreensOpen.value == 0) return;
    void redraw(Element e) {
      e.markNeedsBuild();
      e.visitChildren(redraw);
    }

    void all([_]) {
      if (mounted) context.visitChildElements(redraw);
    }

    // Not while a frame is being built.
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback(all);
      SchedulerBinding.instance.ensureVisualUpdate();
    } else {
      all();
    }
  }

  Future<void> _retry() async {
    setState(() => _reading = true);
    await refreshProfiles(ProviderScope.containerOf(context, listen: false), both: true);
    if (mounted) setState(() => _reading = false);
  }

  @override
  Widget build(BuildContext context) {
    // The profile is read as soon as the shop is known, and kept fresh from
    // here. Nothing else reads it before the first checkout of a walk-in.
    ref.listen(tenantProfileProvider, (_, next) {
      _followMode(next.valueOrNull?['tax_mode']);
      if (!next.isLoading) _readIfFailed();
    });
    ref.listen(connectivityProvider, (_, next) {
      if (next.hasValue && next.value != ConnectivityResult.none) _tryAgain();
    });
    final memory = ref.watch(profileMemoryProvider);
    final text = memory.notice(ref.watch(tenantContextProvider).valueOrNull?.tenantId,
        online: ref.watch(connectivityProvider).valueOrNull != ConnectivityResult.none);
    // Two lines of text at most, and never larger than 1.3 times: New sale and
    // its Checkout button keep their room on a small phone with large text.
    final mq = MediaQuery.of(context);
    final scaler = mq.textScaler.clamp(maxScaleFactor: 1.3);
    final height = text == null ? 0.0 : math.max(48.0, scaler.scale(12.5) * 1.3 * 2 + 8);
    // With the keyboard open on a small phone there is no room to give: the
    // line steps aside and is back when the keyboard closes.
    final hidden = text == null ||
        (mq.viewInsets.bottom > 0 && mq.size.height - mq.viewInsets.bottom - mq.padding.top < _roomNeeded);
    return Column(
      children: [
        if (hidden)
          const SizedBox.shrink()
        else
          Material(
            color: const Color(0xFFFFF1C9),
            child: Container(
              height: height + mq.padding.top,
              padding: EdgeInsets.fromLTRB(16 + mq.padding.left, mq.padding.top, 4 + mq.padding.right, 0),
              child: MediaQuery(
                data: mq.copyWith(textScaler: scaler),
                child: Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(text,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Bl.inter(12.5, w: FontWeight.w600, c: Bl.ink, h: 1.3)),
                      ),
                    ),
                    TextButton(
                      onPressed: _reading ? null : _retry,
                      child: Text(_reading ? 'Checking…' : 'Retry',
                          maxLines: 1,
                          style: Bl.inter(12.5, w: FontWeight.w700, c: Bl.ink)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: MediaQuery(
            data: hidden
                ? mq
                : mq.removePadding(removeTop: true).removeViewPadding(removeTop: true),
            child: widget.child,
          ),
        ),
      ],
    );
  }
}
