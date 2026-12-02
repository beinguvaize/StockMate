// The ⋮ on a list row and the small popup menu it opens.
//
// Lifted out of the client statement (where the payment ⋮ shipped first) so
// bills, supplier payments and the bill screen open the same menu: white,
// 16px corners, 44-high lines, the destructive one last in red behind a
// divider. A line that cannot be used right now stays visible in grey with a
// clock and the plain reason underneath, instead of vanishing.

import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';

/// Vertical ⋮. With a 2px stroke, r .7 draws a solid dot 1.7 across.
const blKebabIcon = '<circle cx="12" cy="5.5" r=".7"/>'
    '<circle cx="12" cy="12" r=".7"/><circle cx="12" cy="18.5" r=".7"/>';
const blEditIcon = '<path d="M4 20h4L19 9l-4-4L4 16v4z"/><path d="M13.5 6.5l4 4"/>';
const blTrashIcon = '<path d="M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13"/>';
const blOpenIcon = '<path d="M6 3h9l4 4v14H6z"/><path d="M9 12h7M9 16h7"/>';
const blClockIcon = '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>';

/// Width of the trailing slot every ledger row ends in.
const double blRowSlotW = 30;

/// One line of a row menu.
class BlMenuAction {
  final String value;
  final String icon;
  final String label;
  final bool danger;

  /// Why the line cannot be used right now. Null: it can.
  final String? held;
  const BlMenuAction(this.value, this.icon, this.label,
      {this.danger = false, this.held});
}

PopupMenuItem<String> _line(BlMenuAction a) {
  final held = a.held != null;
  final c = held ? Bl.faint : (a.danger ? Bl.redDeep : Bl.ink);
  final ic = held ? Bl.faint : (a.danger ? Bl.redDeep : Bl.ink3);
  return PopupMenuItem<String>(
    value: a.value,
    enabled: !held,
    height: 44,
    padding: const EdgeInsets.symmetric(horizontal: 10),
    child: Row(
      children: [
        BlIcon(a.icon, size: 18, color: ic),
        const SizedBox(width: 10),
        Expanded(
          child: Text(a.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Bl.tight(14, w: FontWeight.w600, c: c)),
        ),
        if (held) const BlIcon(blClockIcon, size: 15, color: Bl.faint),
      ],
    ),
  );
}

PopupMenuItem<String> _reason(String text) => PopupMenuItem<String>(
      enabled: false,
      height: 0,
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: Text(text,
          style: Bl.inter(12, w: FontWeight.w500, c: Bl.body, h: 1.4)),
    );

/// The entries, in order: each held line's reason goes under it, said once
/// when the next line is held for the same reason. A divider sits before the
/// first destructive line.
@visibleForTesting
List<PopupMenuEntry<String>> blRowMenuEntries(List<BlMenuAction> actions) {
  final out = <PopupMenuEntry<String>>[];
  var dividerDone = false;
  for (var i = 0; i < actions.length; i++) {
    final a = actions[i];
    if (a.danger && !dividerDone && out.isNotEmpty) {
      out.add(const PopupMenuDivider(height: 5));
      dividerDone = true;
    }
    out.add(_line(a));
    final next = i + 1 < actions.length ? actions[i + 1] : null;
    if (a.held != null && (next == null || next.held != a.held)) {
      out.add(_reason(a.held!));
    }
  }
  return out;
}

/// Opens the menu just below [anchor], right-aligned to it.
Future<String?> showBlRowMenu(
  BuildContext context, {
  required BuildContext anchor,
  required List<BlMenuAction> actions,
  required String semanticLabel,
  double width = 200,
}) async {
  final box = anchor.findRenderObject() as RenderBox?;
  final overlay =
      Navigator.of(context).overlay?.context.findRenderObject() as RenderBox?;
  if (box == null || overlay == null) return null;
  final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
  final bottom =
      box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay);
  // A zero-height rect at the anchor's bottom edge: the menu opens just
  // below it, right-aligned to it.
  final position = RelativeRect.fromRect(
      Rect.fromLTRB(topLeft.dx, bottom.dy - 4, bottom.dx, bottom.dy - 4),
      Offset.zero & overlay.size);
  final reduce = MediaQuery.maybeDisableAnimationsOf(context) == true;
  final anyHeld = actions.any((a) => a.held != null);
  return showMenu<String>(
    context: context,
    position: position,
    color: Bl.white,
    surfaceTintColor: Colors.transparent,
    elevation: 8,
    shadowColor: const Color(0x61111418),
    // A held reason needs room for two short lines.
    constraints: BoxConstraints.tightFor(width: anyHeld ? 250 : width),
    menuPadding: const EdgeInsets.all(6),
    shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Color(0xFFECEBE9))),
    popUpAnimationStyle: reduce ? AnimationStyle.noAnimation : null,
    semanticLabel: semanticLabel,
    items: blRowMenuEntries(actions),
  );
}

/// The ⋮ laid over a row's trailing slot: full row height so the target is
/// taller than 44 without making the row taller. Shaded while its menu is
/// open. [onTap] gets the slot's own context to anchor the menu to.
class BlKebabSlot extends StatelessWidget {
  final String label;
  final bool open;
  final void Function(BuildContext anchor) onTap;
  const BlKebabSlot(
      {super.key, required this.label, required this.open, required this.onTap});

  @override
  Widget build(BuildContext context) => Builder(
        builder: (anchor) => Semantics(
          container: true,
          button: true,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onTap(anchor),
            child: Center(
              child: Container(
                width: blRowSlotW,
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: open ? const Color(0xFFE6E5E3) : null,
                    borderRadius: BorderRadius.circular(999)),
                child: BlIcon(blKebabIcon,
                    size: 18, color: open ? Bl.ink : const Color(0xFF5E646C)),
              ),
            ),
          ),
        ),
      );
}
