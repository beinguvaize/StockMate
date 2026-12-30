import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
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
  bool _reading = false;

  Future<void> _retry() async {
    setState(() => _reading = true);
    await refreshProfiles(ProviderScope.containerOf(context, listen: false), both: true);
    if (mounted) setState(() => _reading = false);
  }

  @override
  Widget build(BuildContext context) {
    final memory = ref.watch(profileMemoryProvider);
    // The shop is asked for only when there is something to say.
    final text = memory.hasNotice
        ? memory.notice(ref.watch(tenantContextProvider).valueOrNull?.tenantId)
        : null;
    return Column(
      children: [
        if (text == null)
          const SizedBox.shrink()
        else
          Material(
            color: const Color(0xFFFFF1C9),
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(text, style: Bl.inter(13, w: FontWeight.w600, c: Bl.ink, h: 1.35)),
                      ),
                    ),
                    TextButton(
                      onPressed: _reading ? null : _retry,
                      child: Text(_reading ? 'Checking…' : 'Retry',
                          style: Bl.inter(13, w: FontWeight.w700, c: Bl.ink)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: text != null,
            child: widget.child,
          ),
        ),
      ],
    );
  }
}
