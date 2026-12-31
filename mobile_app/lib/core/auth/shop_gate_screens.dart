// The screens that replace the app (phoff-05 lock, phoff-06 / 07 shop
// status), on one frame shared with the trial-lapsed screen. Bills kept on
// the phone are counted on each; nothing is deleted.
//
//   OfflineLockScreen   day 0 without internet: no billing, no reading.
//                       Try again re-checks online. NO Sign out here.
//   ShopStatusScreen    SUSPENDED / CANCELLED / EXPIRED found online. Owner:
//                       a WhatsApp support action; staff: "Ask the owner".
//                       A small Sign out, with the bills-not-sent warning.
//   TrialLapsedScreen   the old trial screen on the same frame; its upgrade
//                       goes to WhatsApp support (it named an address that
//                       is not the product's support contact).
//
// The Google Play build (isPlayBuild) says the plan or trial ended and offers
// only Try again and Sign out: Play allows no way to pay outside it.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mobile_app/core/auth/offline_allowance.dart';
import 'package:mobile_app/core/auth/offline_guard.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart' show unsyncedSaleCountProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/support/support_contact.dart';
import 'package:mobile_app/core/sync/sync_ui.dart' show signOutWithBillCheck;
import 'package:mobile_app/core/widgets/logo_mark.dart';
import 'package:mobile_app/core/update/distribution.dart';

const _syncIcon =
    '<path d="M20 11a8 8 0 00-14.9-3M4 4v4h4M4 13a8 8 0 0014.9 3M20 20v-4h-4"/>';
const _chatIcon = '<path d="M21 12a8 8 0 01-11.6 7.1L4 20l1-4.6A8 8 0 1121 12z"/>';
const _shieldIcon =
    '<path d="M12 3l8 3v6c0 4.5-3.4 8.2-8 9-4.6-.8-8-4.5-8-9V6z"/><path d="M8.5 12l2.5 2.5 4.5-5"/>';
const _noWifiIcon =
    '<path d="M2 8.5a15 15 0 0120 0M5 12a10 10 0 0114 0M8.5 15.5a5 5 0 017 0"/><path d="M12 19h.01"/><path d="M3 3l18 18"/>';
const _pauseIcon = '<path d="M9 5v14M15 5v14"/>';
const _clockIcon = '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>';
const _xIcon = '<circle cx="12" cy="12" r="9"/><path d="M9 9l6 6M15 9l-6 6"/>';

/// The frame (the trial-lapsed screen's, in the canvas style): shop name on
/// top, a round icon, the heading, the words, the kept-bills card, buttons.
class ShopStatusFrame extends StatelessWidget {
  const ShopStatusFrame({
    super.key,
    required this.shopName,
    required this.icon,
    required this.iconBg,
    required this.iconFg,
    required this.title,
    required this.body,
    this.kept,
    this.hint,
    this.actions = const [],
    this.footer,
  });

  final String shopName;
  final String icon;
  final Color iconBg;
  final Color iconFg;
  final String title;
  final String body;

  /// The bills-kept card (title, words), or null when there are none.
  final (String, String)? kept;
  final String? hint;
  final List<Widget> actions;
  final Widget? footer;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Bl.white,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(28, 8, 28, 16),
            child: Column(children: [
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                const LogoMark(height: 18),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(shopName.isEmpty ? 'bookledger' : shopName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Bl.tight(14, w: FontWeight.w600, c: Bl.ink3)),
                ),
              ]),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(top: 60),
                  child: Column(children: [
                    Container(
                      width: 88,
                      height: 88,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: iconBg, shape: BoxShape.circle),
                      child: BlIcon(icon, size: 34, color: iconFg),
                    ),
                    const SizedBox(height: 22),
                    Semantics(
                      header: true,
                      child: Text(title,
                          key: const Key('gate-title'),
                          textAlign: TextAlign.center,
                          style: Bl.tight(25, w: FontWeight.w700, ls: -0.03, h: 1.2)),
                    ),
                    const SizedBox(height: 10),
                    Text(body,
                        key: const Key('gate-body'),
                        textAlign: TextAlign.center,
                        style: Bl.inter(15, c: const Color(0xFF55595F), h: 1.5)),
                    if (kept != null)
                      Container(
                        key: const Key('gate-kept'),
                        margin: const EdgeInsets.only(top: 22),
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                        decoration: BoxDecoration(
                            color: Bl.grey, borderRadius: BorderRadius.circular(18)),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 1),
                            child: BlIcon(_shieldIcon, size: 18, color: Bl.green),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(kept!.$1, style: Bl.tight(15, w: FontWeight.w600)),
                              const SizedBox(height: 2),
                              Text(kept!.$2,
                                  style: Bl.inter(13, c: const Color(0xFF55595F), h: 1.45)),
                            ]),
                          ),
                        ]),
                      ),
                    if (hint != null) ...[
                      const SizedBox(height: 16),
                      Text(hint!,
                          textAlign: TextAlign.center,
                          style: Bl.inter(12.5, c: Bl.mute, h: 1.4)),
                    ],
                  ]),
                ),
              ),
              for (var i = 0; i < actions.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                actions[i],
              ],
              ?footer,
            ]),
          ),
        ),
      );
}

String _bills(int n) => n == 1 ? '1 bill' : '$n bills';

Widget _ownerSignOut(VoidCallback onTap) => BlTap(
      label: 'Sign out',
      onTap: onTap,
      child: Padding(
        key: const Key('gate-sign-out-link'),
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Text('Signed in as owner · Sign out',
            style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.mute)),
      ),
    );

/// What a failed Try again says: the code's title and advice (a read, so
/// nothing was saved either way).
String _tryAgainFailed(Object e) {
  final r = classifyError(e, sent: false);
  return '${r.info.title} (${r.chip}). ${r.info.advice}';
}

mixin _TryAgain<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  bool busy = false;
  String? failed;

  /// What Try again reads. Throws the real reason when it cannot.
  Future<void> recheck() => ref.read(offlineLimitProvider.notifier).checkNow();

  Future<void> tryAgain() async {
    if (busy) return;
    setState(() {
      busy = true;
      failed = null;
    });
    try {
      await recheck();
    } catch (e) {
      debugPrint('[offline] Try again failed: $e');
      if (mounted) setState(() => failed = _tryAgainFailed(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget? failedLine() => failed == null
      ? null
      : Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Semantics(
            liveRegion: true,
            child: Text(failed!,
                key: const Key('gate-try-again-failed'),
                textAlign: TextAlign.center,
                style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.amberDeep, h: 1.4)),
          ),
        );
}

/// phoff-05. Replaces the app at day 0 without internet.
class OfflineLockScreen extends ConsumerStatefulWidget {
  const OfflineLockScreen({super.key});

  @override
  ConsumerState<OfflineLockScreen> createState() => _OfflineLockScreenState();
}

class _OfflineLockScreenState extends ConsumerState<OfflineLockScreen>
    with _TryAgain<OfflineLockScreen> {
  @override
  Widget build(BuildContext context) {
    final limit = ref.watch(offlineLimitProvider);
    final g = limit.grace;
    final shop = ref.watch(tenantContextProvider).valueOrNull?.tenant.name ?? '';
    final kept = ref.watch(unsyncedSaleCountProvider).valueOrNull ?? 0;
    final away = g.validatedAt == 0
        ? g.graceDays
        : ((g.effectiveNow - g.validatedAt) ~/ kDayMs).clamp(g.graceDays, 1 << 30);
    return ShopStatusFrame(
      key: const Key('offline-lock'),
      shopName: shop,
      icon: _noWifiIcon,
      iconBg: Bl.grey,
      iconFg: const Color(0xFF55595F),
      title: 'Connect to the internet to continue',
      body: 'This phone has been offline for $away days. Your plan allows '
          '${g.graceDays} days without internet, then we need to check your subscription.',
      kept: kept > 0
          ? (
              '${_bills(kept)} saved on this phone',
              'They are safe and will be sent as soon as you connect. Nothing is deleted.'
            )
          : null,
      hint: 'Turn on mobile data or Wi-Fi, then tap Try again.',
      actions: [
        ?failedLine(),
        BlButton('Try again',
            key: const Key('gate-try-again'),
            height: 52,
            loading: busy,
            leading: const BlIcon(_syncIcon, size: 18, color: Bl.white),
            onTap: tryAgain),
      ],
      // No Sign out here (owner's decision): signing out would strand the
      // bills saved on this phone until the next sign-in.
      footer: BlTap(
        label: 'Need a hand? WhatsApp support',
        onTap: () => openSupportWhatsApp(context,
            'Hi $kSupportName, my bookledger phone for $shop cannot connect to check the subscription.'),
        child: Padding(
          key: const Key('gate-support-link'),
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const BlIcon(_chatIcon, size: 15, color: Bl.amberDeep),
            const SizedBox(width: 6),
            Flexible(
              child: Text('Need a hand? WhatsApp support',
                  textAlign: TextAlign.center,
                  style: Bl.tight(14, w: FontWeight.w600, c: Bl.amberDeep)),
            ),
          ]),
        ),
      ),
    );
  }
}

/// phoff-06 / phoff-07.
class ShopStatusScreen extends ConsumerStatefulWidget {
  const ShopStatusScreen({super.key, required this.status});
  final String status;

  @override
  ConsumerState<ShopStatusScreen> createState() => _ShopStatusScreenState();
}

class _ShopStatusScreenState extends ConsumerState<ShopStatusScreen>
    with _TryAgain<ShopStatusScreen> {
  @override
  Widget build(BuildContext context) {
    final ctx = ref.watch(tenantContextProvider).valueOrNull;
    final shop = ctx?.tenant.name ?? '';
    final owner = ctx?.isOwner ?? false;
    final kept = ref.watch(unsyncedSaleCountProvider).valueOrNull ?? 0;
    final status = blockedStatus(widget.status) ?? 'SUSPENDED';
    final plan = ctx?.storedPlan ?? '';
    final planName = plan.isEmpty ? '' : '${plan[0]}${plan.substring(1).toLowerCase()} ';

    final (String icon, Color bg, Color fg, String title, String body, String wa) =
        switch (status) {
      'EXPIRED' => (
          _clockIcon,
          const Color(0xFFFDEFD9),
          Bl.amberDeep,
          'Your plan has ended',
          'Your ${planName}plan has ended. Renew it to start billing again. '
              'Everything you saved is still here.',
          'Renew on WhatsApp',
        ),
      'CANCELLED' => (
          _xIcon,
          Bl.redSoft,
          Bl.redDeep,
          "This shop's subscription was cancelled",
          'Billing and reports are off. If this is a mistake, or you want to '
              'start again, talk to us.',
          'Talk to us on WhatsApp',
        ),
      _ => (
          _pauseIcon,
          const Color(0xFFFDEFD9),
          Bl.amberDeep,
          'Your shop is on hold',
          'Your subscription has been paused, usually because a payment did not '
              'go through. Billing and reports are off until it is sorted out.',
          'Sort it out on WhatsApp',
        ),
    };

    final play = isPlayBuild;
    final playBody = switch (status) {
      'EXPIRED' => 'Billing is off for now. Everything you saved is still here.',
      'CANCELLED' => 'Billing and reports are off. Everything you saved is still here.',
      _ => 'Billing and reports are off for now. Everything you saved is still here.',
    };
    final ownerName = shop.isEmpty ? 'this shop' : shop;
    final staffBody = '${play ? 'Billing is off for now. Ask the owner of $ownerName.' : 'Billing is off for now. Ask the owner of $ownerName to sort out the subscription.'}'
        '${kept > 0 ? ' Your ${_bills(kept)} ${kept == 1 ? 'is' : 'are'} kept on this phone.' : ''}';

    Future<void> signOut() => signOutWithBillCheck(context, ref);
    final tryAgainButton = BlButton('Try again',
        key: const Key('gate-try-again'),
        kind: play && owner ? BlButtonKind.primary : BlButtonKind.soft,
        height: 52,
        loading: busy,
        onTap: tryAgain);
    final signOutButton = BlButton('Sign out',
        key: const Key('gate-sign-out'), kind: BlButtonKind.soft, height: 52, onTap: signOut);

    final List<Widget> actions;
    Widget? footer;
    if (!owner) {
      actions = [?failedLine(), tryAgainButton, signOutButton];
    } else {
      final waButton = BlButton(wa,
          key: const Key('gate-whatsapp'),
          height: 52,
          leading: const BlIcon(_chatIcon, size: 17, color: Bl.white),
          onTap: () => openSupportWhatsApp(context,
              'Hi $kSupportName, $shop shows "$title" on bookledger. Please help.'));
      if (status == 'CANCELLED' && !play) {
        actions = [?failedLine(), waButton, signOutButton];
      } else {
        actions = [?failedLine(), if (!play) waButton, tryAgainButton];
        footer = _ownerSignOut(signOut);
      }
    }

    return ShopStatusFrame(
      key: Key('shop-status-$status'),
      shopName: shop,
      icon: owner ? icon : _pauseIcon,
      iconBg: owner ? bg : Bl.grey,
      iconFg: owner ? fg : const Color(0xFF55595F),
      title: owner ? title : 'Your shop is on hold',
      body: owner ? (play ? playBody : body) : staffBody,
      kept: owner && kept > 0
          ? (
              '${_bills(kept)} kept on this phone',
              'They stay here and are sent once the shop is active again. Your '
                  'records on the server are untouched.'
            )
          : null,
      actions: actions,
      footer: footer ?? const SizedBox(height: 12),
    );
  }
}

/// The trial-lapsed screen, on the same frame. Its upgrade goes to the
/// product's WhatsApp support; the Play build has Try again instead.
class TrialLapsedScreen extends ConsumerStatefulWidget {
  const TrialLapsedScreen({super.key});

  @override
  ConsumerState<TrialLapsedScreen> createState() => _TrialLapsedScreenState();
}

class _TrialLapsedScreenState extends ConsumerState<TrialLapsedScreen>
    with _TryAgain<TrialLapsedScreen> {
  // The offline check does not decide this screen: the shop's context does.
  @override
  Future<void> recheck() async {
    final id = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    if (id == null) return;
    final row = await ref.read(shopStatusFetcherProvider)(id);
    if (row == null) throw StateError('The shop could not be read. Try again in a moment.');
    ref.invalidate(tenantContextProvider);
  }

  @override
  Widget build(BuildContext context) {
    final ctx = ref.watch(tenantContextProvider).valueOrNull;
    final shop = ctx?.tenant.name ?? '';
    final play = isPlayBuild;
    void signOut() => signOutWithBillCheck(context, ref);
    return ShopStatusFrame(
      key: const Key('trial-lapsed'),
      shopName: shop,
      icon: _clockIcon,
      iconBg: const Color(0xFFFDEFD9),
      iconFg: Bl.amberDeep,
      title: play ? 'Your free trial has ended' : 'Trial expired',
      body: play
          ? 'Billing is off for now. Everything you saved is still here.'
          : 'Your free trial has ended. Please upgrade your plan to continue using bookledger.',
      actions: play
          ? [
              ?failedLine(),
              BlButton('Try again',
                  key: const Key('gate-try-again'),
                  height: 52,
                  loading: busy,
                  onTap: tryAgain),
            ]
          : [
              BlButton('Upgrade on WhatsApp',
                  key: const Key('gate-whatsapp'),
                  height: 52,
                  leading: const BlIcon(_chatIcon, size: 17, color: Bl.white),
                  onTap: () => openSupportWhatsApp(
                      context, 'Hi $kSupportName, I would like to upgrade $shop on bookledger.')),
            ],
      footer: play && (ctx?.isOwner ?? false)
          ? _ownerSignOut(signOut)
          : BlTap(
              label: 'Sign out',
              onTap: signOut,
              child: Padding(
                key: const Key('gate-sign-out-link'),
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Text('Sign out', style: Bl.inter(13, w: FontWeight.w500, c: Bl.mute)),
              ),
            ),
    );
  }
}
