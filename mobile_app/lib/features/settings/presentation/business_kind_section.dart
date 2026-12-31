// Settings, "Kind of business" (20270312). The owner only, online only: the
// server is asked what would change, then asked to do it. Nothing is queued.
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/business/business_kind.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show isMissingFunction;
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

/// The shop's row as the server has it now.
final readShopRowProvider = Provider<Future<Map<String, dynamic>?> Function()>((_) => () async {
      final r = await supabase.rpc('get_my_tenant_context').timeout(const Duration(seconds: 20));
      final row = r == null ? null : (r as Map)['tenant'];
      return row == null ? null : Map<String, dynamic>.from(row as Map);
    });

/// Asked along with the phone's ordinary refresh, so a change made on the web
/// arrives without restarting the app. The shop is read again only when the
/// server answered and the kind differs (or what is shown is the saved copy):
/// a failed read must not disturb the till.
Future<void> rereadShopKind(WidgetRef ref) async {
  final ctx = ref.read(tenantContextProvider).valueOrNull;
  if (ctx == null) return;
  final container = ProviderScope.containerOf(ref.context, listen: false);
  try {
    final row = await ref.read(readShopRowProvider)();
    if (row == null) return;
    if (!ctx.fromServer || container.read(kindUncheckedProvider) || !sameKind(ctx.tenant, Tenant.fromMap(row))) {
      container.invalidate(tenantContextProvider);
    }
  } catch (e) {
    debugPrint('[kind] not re-read: $e');
  }
}

/// A route opened before the shop hid its vehicles must still be finished:
/// My Route stays while the driver has one. Asked only where it is hidden.
bool openRouteKeepsMyRoute(WidgetRef ref, Tenant? t) =>
    !shopShows(t, 'logistics') && ref.watch(activeRouteProvider).valueOrNull != null;

/// A change got no answer: the kind is not known until the shop has been read
/// from the server again. Kept here so that closing a sheet does not lose it.
class KindUnchecked extends Notifier<bool> {
  @override
  bool build() {
    ref.listen(tenantContextProvider, (_, now) {
      if (!now.isLoading && now.valueOrNull?.fromServer == true) state = false;
    });
    return false;
  }

  void set() => state = true;
}

final kindUncheckedProvider = NotifierProvider<KindUnchecked, bool>(KindUnchecked.new);

const kChangeUnanswered =
    'The answer did not come back, so it may or may not have changed. Check the kind of business before trying again.';

const _refusals = {'NOT_OWNER', 'KIND_UNKNOWN', 'KIND_NOT_READY', 'ROUTE_OPEN'};
const _shopIcon = '<path d="M4 10v10h16V10"/><path d="M3 10l2-6h14l2 6z"/><path d="M9 20v-6h6v6"/>';
const _vanIcon =
    '<path d="M2 6h11v10H2z"/><path d="M13 10h5l3 3v3h-8"/><circle cx="6" cy="18" r="1.6"/><circle cx="17" cy="18" r="1.6"/>';
const _lockIcon = '<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 018 0v3"/>';
const _foodIcon = '<path d="M3 2v7a3 3 0 006 0V2"/><path d="M6 2v20"/><path d="M21 15V2a5 5 0 00-5 5v6a2 2 0 002 2h3zm0 0v7"/>';
const _calendarIcon = '<rect x="3" y="4" width="18" height="18" rx="2"/><path d="M16 2v4M8 2v4M3 10h18"/>';
const _cartIcon =
    '<circle cx="8" cy="21" r="1"/><circle cx="19" cy="21" r="1"/><path d="M2 2h2l2.7 12.4a2 2 0 002 1.6h9.7a2 2 0 002-1.6L22 7H5.1"/>';
const _eyeIcon = '<path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/>';
const _eyeOffIcon =
    '<path d="M10.7 5.1A10 10 0 0112 5c7 0 10 7 10 7a13 13 0 01-1.7 2.7M6.6 6.6C3.6 8.6 2 12 2 12s3 7 10 7a10 10 0 005.4-1.6M2 2l20 20"/>';
const _shieldIcon = '<path d="M20 13c0 5-3.5 7.5-8 9-4.5-1.5-8-4-8-9V5c3 0 6-1 8-3 2 2 5 3 8 3z"/><path d="M9 12l2 2 4-4"/>';
const _grey = Color(0xFF7A8088);

/// Why a change could not be read or made. After Change was sent, a lost
/// answer does not mean nothing happened.
String _why(Object e, {required bool applying}) {
  if (e is PostgrestException && _refusals.contains(e.hint)) return e.message;
  // A server without 20270312: it has no such function.
  if (isMissingFunction(e)) return 'This is not available yet. Nothing was changed.';
  if (applying) return kChangeUnanswered;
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
    final unchecked = ref.watch(kindUncheckedProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlGroupHeader('Your shop'),
        if (unchecked)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(kChangeUnanswered, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        Container(
          margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(18)),
          child: _Choice(
            icon: t.businessType == 'WHOLESALE' ? _vanIcon : _shopIcon,
            title: 'Kind of business',
            sub: [
              name,
              // The saved copy: it may have been changed since.
              if (!ctx.fromServer || unchecked) 'not checked yet',
              if (!owner) 'set by owner',
            ].join(' · '),
            trailing: BlIcon(owner ? BlIcons.chevronRight : _lockIcon, size: 16, color: const Color(0xFFA8ADB4)),
            onTap: owner
                ? () => showBlSheet<void>(context: context, builder: (_) => const _KindSheet())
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
  const _KindSheet();
  @override
  ConsumerState<_KindSheet> createState() => _KindSheetState();
}

class _KindSheetState extends ConsumerState<_KindSheet> {
  // Only what was tapped here; the rest is the shop's row as it is now.
  String? _pickedType, _pickedSells;
  Tenant get _tenant => ref.read(tenantContextProvider).value!.tenant;
  String get _type => _pickedType ?? _tenant.businessType;
  String? get _sells => _pickedSells ?? _tenant.sells;
  bool _busy = false;
  String? _error;

  Future<void> _done() async {
    if (_busy) return;
    final ctx = ref.read(tenantContextProvider).value!;
    final t = ctx.tenant;
    final type = _type;
    final sells = type == 'RETAIL' ? _sells : null;
    // With only the saved copy to compare with, the server is asked anyway.
    if (ctx.fromServer && !ref.read(kindUncheckedProvider) && type == t.businessType && (sells == t.sells || type != 'RETAIL')) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final Map<String, dynamic> lists;
    try {
      lists = await ref.read(changeKindProvider)(type, sells, false);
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
        context: context, builder: (_) => _ConfirmSheet(type: type, sells: sells, lists: lists));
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
                  icon: _cartIcon,
                  title: e.value,
                  selected: _sells == e.key,
                  trailing: _radio(_sells == e.key),
                  onTap: () => Navigator.of(ctx).pop(e.key)),
          ]),
        ),
      ]),
    );
    if (picked != null && mounted) setState(() => _pickedSells = picked);
  }

  Widget _kind(String type, String icon, String title, String? sub) {
    // Restaurant and Services cannot be chosen yet; a shop that is one stays one.
    final soon = sub == null && _tenant.businessType != type;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: _Choice(
        icon: icon,
        title: title,
        sub: sub,
        outlined: true,
        selected: _type == type,
        trailing: soon ? BlStatusPill.grey('Coming soon') : _radio(_type == type),
        onTap: soon ? null : () => setState(() => _pickedType = type),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(tenantContextProvider).value == null) return const SizedBox.shrink();
    return SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const BlSheetTitle('Kind of business'),
          _kind('RETAIL', _shopIcon, 'Shop', 'You sell over a counter'),
          _kind('WHOLESALE', _vanIcon, 'Van / wholesale distribution', 'You deliver to shops by van'),
          _kind('RESTAURANT', _foodIcon, 'Restaurant', null),
          _kind('SERVICES', _calendarIcon, 'Services', null),
          if (_type == 'RETAIL') ...[
            const SizedBox(height: 10),
            Container(
              decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(16)),
              child: _Choice(
                  icon: _cartIcon,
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
}

class _ConfirmSheet extends ConsumerStatefulWidget {
  final String type;
  final String? sells;
  final Map<String, dynamic> lists;
  const _ConfirmSheet({required this.type, required this.sells, required this.lists});
  @override
  ConsumerState<_ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends ConsumerState<_ConfirmSheet> {
  bool _busy = false;
  String? _error;

  late Map<String, dynamic> _lists = widget.lists;

  List<String> _keys(String list) => [for (final k in (_lists[list] as List? ?? const [])) '$k'];

  /// The shop changed under this sheet (the web): the lists are asked again.
  Future<void> _askAgain() async {
    try {
      final lists = await ref.read(changeKindProvider)(widget.type, widget.sells, false);
      if (mounted) setState(() => _lists = lists);
    } catch (e) {
      debugPrint('[kind] preview failed: $e');
      if (mounted) setState(() => _error = _why(e, applying: false));
    }
  }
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
      final said = _why(e, applying: true);
      if (said == kChangeUnanswered) container.read(kindUncheckedProvider.notifier).set();
      container.invalidate(tenantContextProvider);
      if (mounted) {
        setState(() {
          _busy = false;
          _error = said;
        });
      }
      return;
    }
    container.invalidate(tenantContextProvider);
    messenger.showSnackBar(SnackBar(
        content: Text('Changed to ${kindName(widget.type, widget.sells)}.'), behavior: SnackBarBehavior.floating));
    if (mounted) Navigator.of(context).pop(true);
  }

  Widget _box(String icon, Color colour, String title, String text) => Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: Bl.tile, borderRadius: BorderRadius.circular(16)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            BlIcon(icon, size: 15, color: colour),
            const SizedBox(width: 8),
            Text(title, style: Bl.tight(14, w: FontWeight.w600)),
          ]),
          const SizedBox(height: 4),
          Text(text, style: Bl.inter(13, c: Bl.ink3, h: 1.4)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    ref.listen(tenantContextProvider, (before, now) {
      final a = before?.value?.tenant, b = now.value?.tenant;
      // Not while this sheet's own change is on its way.
      if (!_busy && a != null && b != null && !sameKind(a, b)) _askAgain();
    });
    final t = ref.watch(tenantContextProvider).value?.tenant;
    if (t == null) return const SizedBox.shrink();
    final hand = _lists['modules'] as Map? ?? const {};
    // The server would refuse (a route is open): said in its words.
    final blocked = (_lists['blocked'] as Map?)?['message'] as String?;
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
        if (_names('show').isNotEmpty) _box(_eyeIcon, const Color(0xFF12803B), 'Will show', _names('show')),
        if (_names('hide').isNotEmpty) _box(_eyeOffIcon, const Color(0xFF6E737A), 'Will hide', _names('hide')),
        if (kept.isNotEmpty) _box(_lockIcon, const Color(0xFFB45309), 'Stays as you set it', kept),
        if (outside.isNotEmpty) _box(_lockIcon, const Color(0xFFB45309), 'Not in your plan', outside),
        _box(
            _shieldIcon,
            const Color(0xFF12803B),
            'No data is deleted',
            'Products, bills, clients and stock stay. ${canChooseAgain(t.businessType) ? 'You can change back any time.' : '${kindName(t.businessType, null)} cannot be chosen again for now.'}'),
        if (blocked != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(blocked, style: Bl.inter(13, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(_error!, style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.redDeep)),
          ),
        const SizedBox(height: 12),
        BlButton('Change', loading: _busy, onTap: _busy || blocked != null ? null : _change),
        const SizedBox(height: 8),
        BlButton('Keep as it is', kind: BlButtonKind.soft, onTap: _busy ? null : () => Navigator.of(context).pop(false)),
      ]),
    );
  }
}
