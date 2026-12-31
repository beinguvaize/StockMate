// Settings, "Kind of business" (20270312). The owner only, online only: the
// server is asked what would change, then asked to do it. Nothing is queued.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/business/business_kind.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/update/distribution.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

typedef ChangeKind = Future<Map<String, dynamic>> Function(String type, String? sells, bool apply);

final changeKindProvider = Provider<ChangeKind>((_) => (type, sells, apply) async {
      final r = await supabase.rpc('change_business_type', params: {
        'p_type': type,
        'p_sells': sells,
        'p_apply': apply,
      }).timeout(const Duration(seconds: 20));
      return Map<String, dynamic>.from(r as Map);
    });

/// The Play build says nothing about plans.
final playBuildProvider = Provider<bool>((_) => kDistribution == Distribution.play);

const _refusals = {'NOT_OWNER', 'KIND_UNKNOWN', 'KIND_NOT_READY'};
const _shopIcon = '<path d="M4 10v10h16V10"/><path d="M3 10l2-6h14l2 6z"/><path d="M9 20v-6h6v6"/>';
const _vanIcon =
    '<path d="M2 6h11v10H2z"/><path d="M13 10h5l3 3v3h-8"/><circle cx="6" cy="18" r="1.6"/><circle cx="17" cy="18" r="1.6"/>';
const _lockIcon = '<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 018 0v3"/>';
const _grey = Color(0xFF7A8088);

/// Why a change could not be read or made. After Change was sent, a lost
/// answer does not mean nothing happened.
String _why(Object e, {required bool applying}) {
  if (e is PostgrestException && _refusals.contains(e.hint)) return e.message;
  if (applying) {
    return 'The answer did not come back, so it may or may not have changed. Check the kind of business before trying again.';
  }
  return classifyFailure(e) == FailureKind.transport
      ? 'Changing this needs the internet. Nothing was changed.'
      : 'That did not work, and nothing was changed. Try again.';
}

class BusinessKindSection extends ConsumerWidget {
  const BusinessKindSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctx = ref.watch(tenantContextProvider).valueOrNull;
    if (ctx == null || !ctx.tenant.knowsKinds) return const SizedBox.shrink();
    final t = ctx.tenant;
    final owner = ctx.isOwner;
    final name = kindName(t.businessType, t.sells);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlGroupHeader('Your shop'),
        Container(
          margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(18)),
          child: _Choice(
            icon: t.businessType == 'WHOLESALE' ? _vanIcon : _shopIcon,
            title: 'Kind of business',
            sub: owner ? name : '$name · set by owner',
            trailing: BlIcon(owner ? BlIcons.chevronRight : _lockIcon, size: 16, color: const Color(0xFFA8ADB4)),
            onTap: owner
                ? () => showBlSheet<void>(context: context, builder: (_) => _KindSheet(tenant: t))
                : () => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                    content: Text('Ask the owner to change this.'), behavior: SnackBarBehavior.floating)),
          ),
        ),
      ],
    );
  }
}

class _Choice extends StatelessWidget {
  final String icon, title;
  final String? sub;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected, outlined;
  const _Choice({
    required this.icon,
    required this.title,
    this.sub,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.outlined = false,
  });

  @override
  Widget build(BuildContext context) {
    final row = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: outlined
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: selected ? Bl.ink : Bl.sep, width: selected ? 2 : 1))
          : null,
      child: Row(children: [
        Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: Bl.white, borderRadius: BorderRadius.circular(11)),
          child: BlIcon(icon, size: 17, color: onTap == null && outlined ? Bl.mute : Bl.ink3),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                style: Bl.tight(14.5, w: FontWeight.w600, c: onTap == null && outlined ? Bl.mute : Bl.ink)),
            if (sub != null) Text(sub!, style: Bl.inter(12, c: _grey)),
          ]),
        ),
        if (trailing != null) ...[const SizedBox(width: 10), trailing!],
      ]),
    );
    if (onTap == null) return row;
    return Semantics(button: true, selected: selected, child: BlTap(onTap: onTap, child: row));
  }
}

Widget _radio(bool on) => Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
          shape: BoxShape.circle, border: Border.all(color: on ? Bl.ink : Bl.sep, width: on ? 6 : 2)),
    );

class _KindSheet extends ConsumerStatefulWidget {
  final Tenant tenant;
  const _KindSheet({required this.tenant});
  @override
  ConsumerState<_KindSheet> createState() => _KindSheetState();
}

class _KindSheetState extends ConsumerState<_KindSheet> {
  late String _type = widget.tenant.businessType;
  late String? _sells = widget.tenant.sells;
  bool _busy = false;
  String? _error;

  Future<void> _done() async {
    if (_busy) return;
    final t = widget.tenant;
    final sells = _type == 'RETAIL' ? _sells : null;
    if (_type == t.businessType && (sells == t.sells || _type != 'RETAIL')) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final Map<String, dynamic> lists;
    try {
      lists = await ref.read(changeKindProvider)(_type, sells, false);
    } catch (e) {
      debugPrint('[kind] preview failed: $e');
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _why(e, applying: false);
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    final done = await showBlSheet<bool>(
        context: context, builder: (_) => _ConfirmSheet(tenant: t, type: _type, sells: sells, lists: lists));
    if (done == true && mounted) Navigator.of(context).pop();
  }

  Future<void> _pickSells() async {
    final picked = await showBlSheet<String>(
      context: context,
      builder: (ctx) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const BlSheetTitle('What you sell', size: 17),
        Flexible(
          child: ListView(shrinkWrap: true, children: [
            for (final e in kSells.entries)
              _Choice(
                  icon: _shopIcon,
                  title: e.value,
                  selected: _sells == e.key,
                  trailing: _radio(_sells == e.key),
                  onTap: () => Navigator.of(ctx).pop(e.key)),
          ]),
        ),
      ]),
    );
    if (picked != null && mounted) setState(() => _sells = picked);
  }

  Widget _kind(String type, String icon, String title, String? sub) {
    // Restaurant and Services cannot be chosen yet; a shop that is one stays one.
    final soon = sub == null && widget.tenant.businessType != type;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: _Choice(
        icon: icon,
        title: title,
        sub: sub,
        outlined: true,
        selected: _type == type,
        trailing: soon ? BlStatusPill.grey('Coming soon') : _radio(_type == type),
        onTap: soon ? null : () => setState(() => _type = type),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const BlSheetTitle('Kind of business'),
          _kind('RETAIL', _shopIcon, 'Shop', 'You sell over a counter'),
          _kind('WHOLESALE', _vanIcon, 'Van / wholesale distribution', 'You deliver to shops by van'),
          _kind('RESTAURANT', _shopIcon, 'Restaurant', null),
          _kind('SERVICES', _shopIcon, 'Services', null),
          if (_type == 'RETAIL') ...[
            const SizedBox(height: 10),
            Container(
              decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(16)),
              child: _Choice(
                  icon: _shopIcon,
                  title: 'What you sell',
                  sub: kSells[_sells] ?? 'Not chosen',
                  trailing: const BlIcon(BlIcons.chevronRight, size: 16, color: Color(0xFFB8BCC2)),
                  onTap: _pickSells),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_error!, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
            ),
          const SizedBox(height: 14),
          BlButton('Done', loading: _busy, onTap: _busy ? null : _done),
        ]),
      );
}

class _ConfirmSheet extends ConsumerStatefulWidget {
  final Tenant tenant;
  final String type;
  final String? sells;
  final Map<String, dynamic> lists;
  const _ConfirmSheet({required this.tenant, required this.type, required this.sells, required this.lists});
  @override
  ConsumerState<_ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends ConsumerState<_ConfirmSheet> {
  bool _busy = false;
  String? _error;

  List<String> _keys(String list) => [for (final k in (widget.lists[list] as List? ?? const [])) '$k'];
  String _names(String list) => _keys(list).expand(switchNames).join(', ');

  Future<void> _change() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(changeKindProvider)(widget.type, widget.sells, true);
    } catch (e) {
      debugPrint('[kind] change failed: $e');
      // It may have changed: read the shop again either way.
      container.invalidate(tenantContextProvider);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _why(e, applying: true);
        });
      }
      return;
    }
    container.invalidate(tenantContextProvider);
    messenger.showSnackBar(SnackBar(
        content: Text('Changed to ${kindName(widget.type, widget.sells)}.'), behavior: SnackBarBehavior.floating));
    if (mounted) Navigator.of(context).pop(true);
  }

  Widget _box(String title, String text) => Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(16)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: Bl.tight(14, w: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(text, style: Bl.inter(13, c: Bl.ink3, h: 1.4)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final t = widget.tenant;
    final hand = widget.lists['modules'] as Map? ?? const {};
    final kept = [
      for (final k in _keys('set_by_owner'))
        if (switchNames(k).isNotEmpty) '${switchNames(k).first}: ${hand[k] == true ? 'on' : 'off'}'
    ].join(', ');
    // Words about a plan never appear in the Play build.
    final outside = ref.watch(playBuildProvider) ? '' : _names('needs_plan');
    return SingleChildScrollView(
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        BlSheetTitle('Change to ${kindName(widget.type, widget.sells)}?'),
        const SizedBox(height: 6),
        Text('${t.name} is a ${kindName(t.businessType, t.sells)} now.', style: Bl.inter(13.5, c: Bl.ink3)),
        if (_names('show').isNotEmpty) _box('Will show', _names('show')),
        if (_names('hide').isNotEmpty) _box('Will hide', _names('hide')),
        if (kept.isNotEmpty) _box('Stays as you set it', kept),
        if (outside.isNotEmpty) _box('Not in your plan', outside),
        _box('No data is deleted', 'Products, bills, clients and stock stay. You can change back any time.'),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(_error!, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        const SizedBox(height: 12),
        BlButton('Change', loading: _busy, onTap: _busy ? null : _change),
        const SizedBox(height: 8),
        BlButton('Keep as it is', kind: BlButtonKind.soft, onTap: _busy ? null : () => Navigator.of(context).pop(false)),
      ]),
    );
  }
}
