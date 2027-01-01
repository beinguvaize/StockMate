// What came of a Discard (discard_check.dart), in the words of the web's Sync
// Diagnostics. Nothing is said when it was discarded: the entry is gone from
// the list and stands under "Discarded on this phone".

import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/discard_check.dart';
import 'package:mobile_app/core/utils/money.dart';

String _named(DiscardOutcome o) => switch (o.what) {
      'bill' => 'Bill ${o.id}',
      'payment' => 'This payment',
      'purchase' => 'This purchase',
      _ => 'This change',
    };

/// The title and the sentence for [o]; null when there is nothing to say.
({String title, String message})? discardWords(DiscardOutcome o) => switch (o.kind) {
      DiscardKind.discarded => null,
      DiscardKind.saved => (
          title: 'Nothing was discarded',
          message: '${_named(o)} is already saved. The server has it'
              '${o.amount == null ? '' : ', for ${Money.inrExact(o.amount!)}'}. '
              '${o.gone == null ? 'It is in your books.\n\nDo not enter it again.' : 'It was ${o.gone} since.\n\nLook at it before you enter it again.'}',
        ),
      DiscardKind.kept => (
          title: 'Nothing was discarded',
          message: 'Why: ${o.why}.'
              '${o.what == 'change' ? '' : '\n\n${_named(o)} is discarded only when the server says that it does not have it.'}',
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
