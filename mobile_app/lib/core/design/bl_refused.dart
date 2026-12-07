// The "cannot be deleted" sheet (boards 08, 13, 16): a grey clock, the
// title, a grey box with a short heading over the server's own sentence, then
// the next step (when the phone has a screen for it) above Close.
//
// The bill, purchase and client delete sheets all end here when the delete
// cannot go, so the three read the same.

import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart' show blClockIcon;
import 'package:mobile_app/core/design/bl_widgets.dart';

/// A next-step button under the reason: "Make a purchase return".
class BlNextStep {
  final String label;
  final VoidCallback onTap;
  const BlNextStep(this.label, this.onTap);
}

/// The sheet's children, top to bottom.
List<Widget> blRefusedBody({
  required String title,
  String? heading,
  required String reason,
  BlNextStep? next,
  required VoidCallback onClose,
}) =>
    [
      const SizedBox(height: 6),
      Center(
        child: Container(
          width: 48,
          height: 48,
          alignment: Alignment.center,
          decoration: const BoxDecoration(
              color: Color(0xFFF1F1F1), shape: BoxShape.circle),
          child: const BlIcon(blClockIcon, size: 20, color: Color(0xFF5E646C)),
        ),
      ),
      const SizedBox(height: 10),
      Semantics(
        header: true,
        child: Text(title,
            textAlign: TextAlign.center,
            style: Bl.tight(19, w: FontWeight.w700, ls: -0.02, h: 1.25)),
      ),
      Semantics(
        liveRegion: true,
        container: true,
        child: Container(
          key: const ValueKey('refused-reason'),
          margin: const EdgeInsets.only(top: 14),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
              color: const Color(0xFFF7F7F6),
              borderRadius: BorderRadius.circular(12)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (heading != null) ...[
                Text(heading,
                    style: Bl.tight(13.5, w: FontWeight.w600, ls: 0, c: Bl.ink)),
                const SizedBox(height: 3),
              ],
              Text(reason,
                  style: Bl.inter(13, c: const Color(0xFF4A4F56), h: 1.45)),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      if (next != null) ...[
        BlButton(next.label, onTap: next.onTap),
        const SizedBox(height: 8),
      ],
      BlButton('Close', kind: BlButtonKind.soft, onTap: onClose),
    ];
