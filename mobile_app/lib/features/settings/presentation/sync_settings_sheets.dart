// The two single-choice sheets of Settings > App (sync-02/03, sync-08/09).
// A choice applies on tap (no Save). Live is shown locked.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';

const _ink = Color(0xFF111418);
const _grey = Color(0xFF7A8088);
const _dim = Color(0xFFA8ADB4);
const _lock =
    '<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 018 0v3"/>';
const _tick = '<path d="M5 12l5 5 9-10"/>';
const _warn = '<path d="M12 4l9 16H3z"/><path d="M12 10v4M12 17v.5"/>';
const _info = '<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8h.01"/>';

Widget _tag(String t) => Container(
      margin: const EdgeInsets.only(left: 6),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
      decoration: BoxDecoration(
          color: const Color(0xFFE3F5EA), borderRadius: BorderRadius.circular(999)),
      child: Text(t,
          style: Bl.tight(10.5, w: FontWeight.w600, ls: 0, c: const Color(0xFF17663A))),
    );

class _Option extends StatelessWidget {
  const _Option({
    required this.title,
    required this.line,
    required this.selected,
    this.tag,
    this.locked = false,
    this.onTap,
    super.key,
  });
  final String title;
  final String line;
  final String? tag;
  final bool selected;
  final bool locked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final body = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
      decoration: BoxDecoration(
          color: selected ? Bl.tile : null, borderRadius: BorderRadius.circular(11)),
      child: Row(children: [
        if (locked) ...[
          Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: const Color(0xFFEFEEEC), borderRadius: BorderRadius.circular(9)),
            child: const BlIcon(_lock, size: 16, color: _dim),
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(
                  child: Text(title,
                      style: Bl.tight(14.5, w: FontWeight.w600, c: locked ? _dim : _ink))),
              if (tag != null) _tag(tag!),
            ]),
            const SizedBox(height: 2),
            Text(line, style: Bl.inter(12, c: _grey, h: 1.4)),
          ]),
        ),
        if (locked)
          const Padding(
              padding: EdgeInsets.only(left: 10), child: BlIcon(_lock, size: 16, color: _dim))
        else if (selected)
          const Padding(
              padding: EdgeInsets.only(left: 10), child: BlIcon(_tick, size: 16, color: _ink)),
      ]),
    );
    return Semantics(
      button: !locked,
      selected: selected,
      enabled: !locked,
      label: '$title. $line',
      excludeSemantics: true,
      child: locked || onTap == null ? body : BlTap(onTap: onTap, child: body),
    );
  }
}

Widget _amber(Widget text) => Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
          color: const Color(0xFFFFF1C9), borderRadius: BorderRadius.circular(12)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Padding(
            padding: EdgeInsets.only(top: 1),
            child: BlIcon(_warn, size: 16, color: Color(0xFF6B4E00))),
        const SizedBox(width: 8),
        Expanded(child: text),
      ]),
    );

Widget _note(String bold, [String rest = '']) => Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F7F6),
        border: Border.all(color: const Color(0xFFEDEDED)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Padding(
            padding: EdgeInsets.only(top: 1),
            child: BlIcon(_info, size: 16, color: Color(0xFF5E646C))),
        const SizedBox(width: 8),
        Expanded(
          child: Text.rich(TextSpan(children: [
            TextSpan(
                text: bold,
                style: Bl.inter(13, w: FontWeight.w600, c: const Color(0xFF2E343B), h: 1.45)),
            if (rest.isNotEmpty)
              TextSpan(text: rest, style: Bl.inter(13, c: const Color(0xFF5E646C), h: 1.45)),
          ])),
        ),
      ]),
    );

TextStyle get _amberStyle => Bl.inter(12.5, w: FontWeight.w500, c: const Color(0xFF6B4E00), h: 1.45);

/// Applies a change and shows the refusal if there is one. The sheet stays
/// open on the new choice (it applies on tap).
Future<void> _apply(BuildContext context, WidgetRef ref,
    Future<void> Function(ShopSyncSettingsRepository, TenantContext?) write) async {
  try {
    final ctx = ref.read(tenantContextProvider).valueOrNull ??
        await ref.read(tenantContextProvider.future);
    await write(ref.read(shopSyncSettingsRepositoryProvider), ctx);
  } on SettingsWriteUnconfirmed {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
        key: Key('sync-setting-unconfirmed'),
        content: Text(SettingsWriteUnconfirmed.reason),
        behavior: SnackBarBehavior.floating,
      ));
    }
  } on SettingsWriteRefused catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        key: const Key('sync-setting-refused'),
        content: Text(e.reason),
        behavior: SnackBarBehavior.floating,
      ));
    }
  }
}

/// sync-02 / sync-03.
class SyncModeSheet extends ConsumerWidget {
  const SyncModeSheet({super.key});

  static Future<void> show(BuildContext context) =>
      showBlSheet<void>(context: context, builder: (_) => const SyncModeSheet());

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(currentShopSyncSettingsProvider);
    final current = s.syncMode;
    const options = [SyncMode.live, SyncMode.tenMinutes, SyncMode.hour, SyncMode.manual];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlSheetTitle(SyncStrings.syncRow, size: 17),
        const SizedBox(height: 12),
        Text(SyncStrings.syncIntro, style: Bl.inter(13, c: const Color(0xFF5E646C), h: 1.45)),
        const SizedBox(height: 8),
        for (final m in options)
          _Option(
            key: Key('sync-option-${syncModeValue(m)}'),
            title: SyncStrings.syncLabel(m),
            line: SyncStrings.syncLine(m),
            tag: m == SyncMode.tenMinutes ? SyncStrings.recommended : null,
            locked: m == SyncMode.live && s.isLiveLocked,
            selected: m == current,
            onTap: m == current
                ? null
                : () => _apply(context, ref, (r, ctx) => r.setSyncMode(ctx, m)),
          ),
        if (current == SyncMode.hour)
          _amber(Text.rich(TextSpan(children: [
            TextSpan(
                text: SyncStrings.syncHourWarnBold,
                style: _amberStyle.copyWith(fontWeight: FontWeight.w600)),
            TextSpan(text: SyncStrings.syncHourWarnRest, style: _amberStyle),
          ]))),
        // True to the shop's Send my bills choice: batched bills are not
        // on the server straight away.
        _note(
            s.holdsBills ? SyncStrings.syncNoteBatchBold : SyncStrings.syncNoteBold,
            SyncStrings.syncNoteRest),
      ],
    );
  }
}

/// sync-08 / sync-09.
class SendBillsModeSheet extends ConsumerWidget {
  const SendBillsModeSheet({super.key});

  static Future<void> show(BuildContext context) =>
      showBlSheet<void>(context: context, builder: (_) => const SendBillsModeSheet());

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(currentShopSyncSettingsProvider).sendBillsMode;
    final warn = SyncStrings.sendWarn(current);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlSheetTitle(SyncStrings.sendRow, size: 17),
        const SizedBox(height: 12),
        Text(SyncStrings.sendIntro, style: Bl.inter(13, c: const Color(0xFF5E646C), h: 1.45)),
        const SizedBox(height: 8),
        for (final m in SendBillsMode.values)
          _Option(
            key: Key('send-option-${sendBillsModeValue(m)}'),
            title: SyncStrings.sendLabel(m),
            line: SyncStrings.sendLine(m),
            tag: m == SendBillsMode.atOnce ? SyncStrings.safest : null,
            selected: m == current,
            onTap: m == current
                ? null
                : () => _apply(context, ref, (r, ctx) => r.setSendBillsMode(ctx, m)),
          ),
        if (warn != null)
          _amber(Text.rich(TextSpan(children: [
            TextSpan(
                text: SyncStrings.sendWarnTitle(current),
                style: _amberStyle.copyWith(fontWeight: FontWeight.w600)),
            for (final w in warn) TextSpan(text: '\n· $w', style: _amberStyle),
          ]))),
        _note(SyncStrings.sendNoteBold),
      ],
    );
  }
}
