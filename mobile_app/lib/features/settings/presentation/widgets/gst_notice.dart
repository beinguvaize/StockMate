import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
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

  Future<void> _retry() async {
    setState(() => _reading = true);
    await refreshProfiles(ProviderScope.containerOf(context, listen: false), both: true);
    if (mounted) setState(() => _reading = false);
  }

  @override
  Widget build(BuildContext context) {
    // The profile is read as soon as the shop is known, and kept fresh from
    // here. Nothing else reads it before the first checkout of a walk-in, and
    // that sheet does not redraw when the GST mode lands after it opened.
    ref.listen(tenantProfileProvider, (_, _) {}, onError: (_, _) {});
    final memory = ref.watch(profileMemoryProvider);
    // The shop is asked for only when there is something to say.
    final text = memory.hasNotice
        ? memory.notice(ref.watch(tenantContextProvider).valueOrNull?.tenantId)
        : null;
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
