// A Discard (discard_check.dart) on the screen: that the server is being asked,
// and what came of it, in the words of the web's Sync Diagnostics. Nothing is said when it was discarded: the entry is gone from
// the list and stands under "Discarded on this phone".

import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/discard_check.dart';
import 'package:mobile_app/core/utils/money.dart';

String _named(DiscardOutcome o) => switch (o.what) {
      'bill' => 'Bill ${o.id}',
      'payment' => 'This payment',
      'purchase' || 'expense' || 'product' => 'This ${o.what}',
      _ => 'This change',
    };

/// The title and the sentence for [o]; null when there is nothing to say.
({String title, String message})? discardWords(DiscardOutcome o) => switch (o.kind) {
      DiscardKind.discarded => null,
      DiscardKind.saved when o.what == 'void' || o.what == 'removal' => (
          title: 'Nothing was discarded',
          message: o.what == 'void'
              ? 'Bill ${o.id} is already cancelled. The server has done it.'
              : 'This payment is already removed. The server has done it.',
        ),
      DiscardKind.saved => (
          title: 'Nothing was discarded',
          message: '${_named(o)} is already saved. The server has it'
              '${o.amount == null ? '' : ', for ${Money.inrExact(o.amount!)}'}. '
              '${o.gone == null ? 'It is in your ${o.what == 'product' ? 'list' : 'books'}.\n\nDo not enter it again.' : 'It was ${o.gone} since.\n\nLook at it before you enter it again.'}',
        ),
      DiscardKind.kept => (
          title: 'Nothing was discarded',
          message: 'Why: ${o.why}.'
              '${const {'change', 'void', 'removal'}.contains(o.what) ? '' : '\n\n${_named(o)} is discarded only when the server says that it does not have it.'}',
        ),
    };

Future<void> showDiscardOutcome(BuildContext? context, DiscardOutcome o) async {
  final words = discardWords(o);
  if (words == null || context == null || !context.mounted) return;
  await showBlDialog<void>(
    context: context,
    title: words.title,
    message: words.message,
    actions: (ctx) => [BlButton('OK', onTap: () => Navigator.pop(ctx))],
  );
}

/// Covers the screen while the server is asked, until [end]: the list behind it
/// cannot be pressed meanwhile.
Future<void> showDiscardAsking(BuildContext? context, Future<void> end) async {
  if (context == null || !context.mounted) return;
  await showGeneralDialog<void>(
    context: context,
    barrierColor: Bl.shade,
    transitionDuration: Duration.zero,
    pageBuilder: (_, _, _) => _Asking(end),
  );
}

class _Asking extends StatefulWidget {
  const _Asking(this.end);
  final Future<void> end;

  @override
  State<_Asking> createState() => _AskingState();
}

class _AskingState extends State<_Asking> {
  @override
  void initState() {
    super.initState();
    widget.end.whenComplete(() {
      if (!mounted) return;
      // Not pop(): another screen can have come over this one.
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) Navigator.of(context).removeRoute(route);
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 22),
            child: Material(
              color: Bl.white,
              borderRadius: BorderRadius.circular(26),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Semantics(
                  liveRegion: true,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                          width: 18, height: 18, child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2)),
                      const SizedBox(width: 14),
                      Flexible(child: Text('Asking the server…', style: Bl.inter(14, w: FontWeight.w500))),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}
