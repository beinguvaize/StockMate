// The pieces of barcode fill on Add Product (approved barcode-fill board).

import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/inventory/data/catalog_lookup.dart';
import 'package:mobile_app/features/inventory/presentation/widgets/product_photo.dart';

const _cloudOff =
    '<path d="M3 3l18 18M9 5.3A6 6 0 0117.7 10 4 4 0 0121 14a4 4 0 01-.9 2.5M6.5 8.6A5 5 0 007 18h9"/>';
const _notFound =
    '<circle cx="11" cy="11" r="7"/><path d="M21 21l-4.3-4.3M9 9l4 4M13 9l-4 4"/>';
const _copy =
    '<rect x="8" y="8" width="12" height="12" rx="2"/><path d="M16 8V5a1 1 0 00-1-1H5a1 1 0 00-1 1v10a1 1 0 001 1h3"/>';

/// The line under the barcode box. Read out when it changes.
class LookStatus extends StatelessWidget {
  const LookStatus(this.kind, {super.key, this.onSee});
  final LookKind kind;
  final VoidCallback? onSee;

  @override
  Widget build(BuildContext context) {
    final ink = switch (kind) {
      LookKind.dup => Bl.amberDeep,
      LookKind.part => const Color(0xFF17663A),
      _ => Bl.body,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1.5),
            child: kind == LookKind.looking
                ? SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 1.8, color: ink),
                  )
                : BlIcon(
                    switch (kind) {
                      LookKind.dup => _copy,
                      LookKind.none => _notFound,
                      LookKind.part || LookKind.found => BlIcons.check,
                      _ => _cloudOff,
                    },
                    size: 14,
                    color: ink,
                  ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Text(kind.words,
                      style: Bl.inter(13.5, w: FontWeight.w500, c: ink)),
                ),
                if (kind == LookKind.dup && onSee != null)
                  Semantics(
                    button: true,
                    child: BlTap(
                      onTap: onSee,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 2, bottom: 8, right: 24),
                        child: Text('See it',
                            style: Bl.tight(13.5, w: FontWeight.w600, ls: 0, c: ink)
                                .copyWith(decoration: TextDecoration.underline, decorationColor: ink)),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// What was found, where it came from, and the way back.
class BarcodeFillCard extends StatelessWidget {
  const BarcodeFillCard({super.key, required this.name, required this.item, required this.category, required this.onUndo});
  final String name;
  final CatalogItem item;
  final String? category;
  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Bl.tile,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Bl.line),
        ),
        child: Row(
          children: [
            ExcludeSemantics(child: ProductPicture(name: name, image: null)),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name, style: Bl.tight(14.5, w: FontWeight.w600, ls: 0)),
                  Text([item.brand, item.size, category].nonNulls.join(' · '),
                      style: Bl.inter(13, c: Bl.ink3)),
                  Text('From ${item.source}.', style: Bl.inter(12.5, c: Bl.body)),
                  Text('Check before you save.', style: Bl.inter(12.5, c: Bl.body)),
                ],
              ),
            ),
            const SizedBox(width: 8),
            _Pill('Undo', onTap: onUndo, ground: Bl.white, ink: Bl.ink, line: true),
          ],
        ),
      );
}

/// Ours, waiting below what was typed.
class FillSuggestion extends StatelessWidget {
  const FillSuggestion(this.value, {super.key, required this.onUse});
  final String value;
  final VoidCallback onUse;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(
          children: [
            Expanded(
              child: Text.rich(
                TextSpan(text: 'We found: ', children: [
                  TextSpan(
                      text: value,
                      style: Bl.inter(13, w: FontWeight.w600, c: Bl.ink)),
                ]),
                style: Bl.inter(13, c: Bl.body),
              ),
            ),
            const SizedBox(width: 10),
            _Pill('Use', label: 'Use $value', onTap: onUse, ground: Bl.amberSoft, ink: Bl.amberDeep),
          ],
        ),
      );
}

/// Beside the label of a field we filled and nobody has changed since.
class FilledTag extends StatelessWidget {
  const FilledTag({super.key});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
        decoration: BoxDecoration(
            color: Bl.greenSoft, borderRadius: BorderRadius.circular(999)),
        child: Text('Filled for you',
            style: Bl.tight(11.5, w: FontWeight.w600, ls: 0, c: const Color(0xFF17663A))),
      );
}

class _Pill extends StatelessWidget {
  const _Pill(this.text, {required this.onTap, required this.ground, required this.ink, this.label, this.line = false});
  final String text;
  final String? label;
  final VoidCallback onTap;
  final Color ground;
  final Color ink;
  final bool line;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label ?? text,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 38),
            padding: const EdgeInsets.symmetric(horizontal: 15),
            decoration: BoxDecoration(
              color: ground,
              borderRadius: BorderRadius.circular(999),
              border: line ? Border.all(color: Bl.line) : null,
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(text, style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: ink)),
            ]),
          ),
        ),
      );
}
