// The renew poster on the phone (approved mockup mockups/subscription-lock,
// frames 02 owner and 06 staff), the gate on entry screens, the lock badge,
// and the app-wide listener that opens the poster on a PLAN-03 refusal.
//
// Words are the web's (src/components/planlock/RenewPoster.jsx); plan name,
// price and limits come from plans.dart (checked against tenancy.js).
//
// Owner: Renew now and Compare all plans open the web app's plan page
// (/settings?tab=pricing) in the browser, where the plan picker and payment
// are (the phone has no checkout). With online payment off (the create-order
// function says no, same answer as the web) the button reads "Contact us to
// renew" and there is no payment line.
// Staff: who can renew, no price, no pay button; OK closes.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/plan/plan_lock.dart';
import 'package:mobile_app/core/print/web_print_service.dart' show appNavigatorKey;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/widgets/logo_mark.dart';

/// The web app, where renewing and paying happen (same switch as printing).
const String kWebAppUrl = String.fromEnvironment('WEB_BASE_URL', defaultValue: 'https://app.bookledger.in');

/// The web app's plan page (the sign-in page brings the owner back here).
const String kRenewUrl = '$kWebAppUrl/settings?tab=pricing';

/// May this signed-in owner pay online right now? Asked of create-order
/// ({action: 'availability'}), the same answer the web uses. true / false is
/// the server's answer; null means it could not be read (offline, function
/// missing): shown as off, and asked again the next time the poster opens,
/// so one offline try does not leave it off for the whole app run.
/// Tests override it.
final onlinePaymentAvailableProvider = FutureProvider<bool?>((ref) async {
  try {
    final res = await supabase.functions
        .invoke('create-order', body: {'action': 'availability'})
        .timeout(const Duration(seconds: 6));
    final data = res.data;
    return data is Map && data['online_payment_available'] == true;
  } catch (e) {
    // ignore: avoid_print
    print('[planLock] payment availability not read, treating as off for now: $e');
    return null;
  }
});

const _benefitIcons = <String, IconData>{
  'bills': LucideIcons.receipt,
  'stock': LucideIcons.package,
  'dues': LucideIcons.wallet,
  'gst': LucideIcons.barChart3,
  'devices': LucideIcons.monitorSmartphone,
  'backup': LucideIcons.uploadCloud,
};

const _paper = Color(0xFFF7F5F1);
const _tileLine = Color(0xFFEBE7E0);

Future<void> _openRenew(BuildContext context) async {
  final ok = await launchUrl(Uri.parse(kRenewUrl), mode: LaunchMode.externalApplication).catchError((
    Object e,
  ) {
    // ignore: avoid_print
    print('[planLock] could not open the web app: $e');
    return false;
  });
  if (!ok && context.mounted) {
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('Could not open the browser. Renew from bookledger on a computer.')));
  }
}

/// The poster's content, top to bottom (one column: the phone layout).
class RenewPosterBody extends StatelessWidget {
  const RenewPosterBody({
    super.key,
    required this.owner,
    required this.shopName,
    required this.lock,
    this.ownerName,
    required this.onClose,
    this.onRenew,
    this.onCompare,
    this.showArt = true,
    this.payOn = false,
  });

  final bool owner;
  final String? shopName;
  final String? ownerName;
  final PlanLock lock;
  final VoidCallback onClose;
  final VoidCallback? onRenew;
  final VoidCallback? onCompare;

  /// Off in tests (no image decoding there).
  final bool showArt;

  /// Online payment open for this owner (create-order availability). Off:
  /// "Contact us to renew", no payment promise. Same rule as the web.
  final bool payOn;

  @override
  Widget build(BuildContext context) {
    final offer = planOffer(lock.lastPlan);
    final shop = (shopName ?? '').trim().isEmpty ? 'your shop' : shopName!.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: showArt
                  ? Image.asset('assets/images/renew_art.webp', fit: BoxFit.cover, excludeFromSemantics: true)
                  : const ColoredBox(color: _paper),
            ),
            Positioned(
              left: 14,
              top: 14,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(999)),
                child: const LogoMark(height: 18),
              ),
            ),
            Positioned(
              right: 12,
              top: 12,
              child: Semantics(
                button: true,
                label: 'Close',
                child: InkWell(
                  key: const Key('poster-close'),
                  onTap: onClose,
                  customBorder: const CircleBorder(),
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: const BoxDecoration(color: Color(0xB3111418), shape: BoxShape.circle),
                    child: const Icon(LucideIcons.x, size: 17, color: Colors.white),
                  ),
                ),
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border.all(color: const Color(0xFFF3D3A6)),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(LucideIcons.lock, size: 12, color: Bl.amberDeep),
                    const SizedBox(width: 6),
                    Text(
                      endedLine(lock.endedOn).toUpperCase(),
                      style: Bl.tight(11, w: FontWeight.w700, c: Bl.amberDeep, ls: 0.04),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Semantics(
                header: true,
                child: Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: 'Keep your shop billing '),
                      TextSpan(
                        text: 'without a break',
                        style: Bl.tight(24, w: FontWeight.w700, c: Bl.amberDeep, ls: -0.035),
                      ),
                    ],
                  ),
                  style: Bl.tight(24, w: FontWeight.w700, ls: -0.035, h: 1.12),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                owner
                    ? 'Renew and billing opens again on every phone and computer of $shop, right away.'
                    : 'Once the owner renews, billing opens again on every phone, computer and till of $shop.',
                style: Bl.inter(13, c: Bl.ink2, h: 1.5),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 6),
                child: Text(
                  'RENEWING GIVES YOU BACK',
                  style: Bl.tight(10.5, w: FontWeight.w700, c: Bl.mute, ls: 0.06),
                ),
              ),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 6,
                crossAxisSpacing: 6,
                childAspectRatio: 3.1,
                padding: EdgeInsets.zero,
                children: [
                  for (final b in posterBenefits(lock.lastPlan))
                    Container(
                      key: ValueKey('benefit-${b.key}'),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        border: Border.all(color: _tileLine),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 26,
                            height: 26,
                            decoration: BoxDecoration(color: Bl.amberSoft, borderRadius: BorderRadius.circular(8)),
                            child: Icon(_benefitIcons[b.key], size: 15, color: Bl.amberDeep),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  b.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Bl.tight(11.5, w: FontWeight.w700),
                                ),
                                Text(
                                  b.sub,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Bl.inter(10.5, w: FontWeight.w600, c: Bl.mute),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PlanCard(
                icon: owner ? LucideIcons.crown : LucideIcons.user,
                kicker: owner ? 'YOUR LAST PLAN' : 'ONLY THE OWNER CAN RENEW',
                name: owner
                    ? offer.label
                    : (ownerName?.trim().isNotEmpty == true ? ownerName!.trim() : 'The shop owner'),
                sub: owner ? offer.summary : 'Shop owner · ${offer.label} plan',
                price: owner ? offer.price : null,
                perDay: owner ? offer.perDay : null,
              ),
              const SizedBox(height: 10),
              if (owner) ...[
                BlButton(payOn ? 'Renew now' : 'Contact us to renew', key: const Key('poster-renew'), height: 52, onTap: onRenew),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: TextButton(
                        key: const Key('poster-compare'),
                        onPressed: onCompare,
                        child: Text('Compare all plans', style: Bl.tight(13.5, w: FontWeight.w600)),
                      ),
                    ),
                    Flexible(
                      child: TextButton(
                        key: const Key('poster-not-now'),
                        onPressed: onClose,
                        child: Text(
                          'Not now',
                          style: Bl.tight(13.5, w: FontWeight.w600, c: Bl.mute),
                        ),
                      ),
                    ),
                  ],
                ),
                const _Trust(LucideIcons.check, 'Your bills, stock and customers are all still here', Bl.green),
                payOn
                    ? const _Trust(LucideIcons.shieldCheck, 'Secure payment by Razorpay', Bl.green)
                    : const _Trust(LucideIcons.shieldCheck, 'Contact us · We set up your renewal', Bl.green),
              ] else ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    'Ask the shop owner to renew',
                    textAlign: TextAlign.center,
                    style: Bl.tight(14, w: FontWeight.w600),
                  ),
                ),
                BlButton('OK', key: const Key('poster-ok'), height: 52, onTap: onClose),
                const SizedBox(height: 8),
                const _Trust(LucideIcons.check, 'Your bills, stock and customers are all still here', Bl.green),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    required this.icon,
    required this.kicker,
    required this.name,
    required this.sub,
    this.price,
    this.perDay,
  });
  final IconData icon;
  final String kicker;
  final String name;
  final String sub;
  final String? price;
  final String? perDay;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(color: const Color(0xFF16181C), borderRadius: BorderRadius.circular(16)),
    child: Row(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            gradient: const LinearGradient(colors: [Color(0xFFFBBF24), Color(0xFFD97706)]),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(icon, size: 20, color: const Color(0xFF2A1503)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                kicker,
                style: Bl.tight(10, w: FontWeight.w700, c: const Color(0xFF9CA3AF), ls: 0.06),
              ),
              Text(
                name,
                style: Bl.tight(18, w: FontWeight.w700, c: Colors.white),
              ),
              Text(
                sub,
                style: Bl.inter(11.5, w: FontWeight.w500, c: const Color(0xFFB8BDC6)),
              ),
            ],
          ),
        ),
        if (price != null)
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: price,
                      style: Bl.tight(20, w: FontWeight.w700, c: Colors.white),
                    ),
                    TextSpan(
                      text: ' / year',
                      style: Bl.inter(11, c: const Color(0xFF9CA3AF)),
                    ),
                  ],
                ),
              ),
              if (perDay != null)
                Text(
                  perDay!,
                  style: Bl.tight(11.5, w: FontWeight.w700, c: const Color(0xFFFBBF24)),
                ),
            ],
          ),
      ],
    ),
  );
}

class _Trust extends StatelessWidget {
  const _Trust(this.icon, this.text, this.color);
  final IconData icon;
  final String text;
  final Color color;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            text,
            style: Bl.inter(12, w: FontWeight.w600, c: Bl.ink2),
          ),
        ),
      ],
    ),
  );
}

/// The owner's "pay online" answer for a poster about to open. A cached
/// "could not read" is dropped first, so it is asked again now.
Future<bool> readPayOn(WidgetRef ref) async {
  final cached = ref.read(onlinePaymentAvailableProvider);
  if (cached.hasValue && cached.value == null) ref.invalidate(onlinePaymentAvailableProvider);
  try {
    return await ref.read(onlinePaymentAvailableProvider.future).timeout(const Duration(seconds: 6)) == true;
  } catch (_) {
    return false;
  }
}

/// Opens the poster as a tall sheet. Owner or staff is read from the shop.
Future<void> showRenewPoster(BuildContext context, WidgetRef ref) async {
  final ctx = ref.read(tenantContextProvider).valueOrNull;
  final lock = currentPlanLock(ref);
  final owner = ctx?.isOwner ?? false;
  // Owners only: may they pay online? Asked before the sheet opens so the
  // button never changes under a finger; no answer in time is "off".
  var payOn = false;
  if (owner) {
    payOn = await readPayOn(ref);
    if (!context.mounted) return;
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: _paper,
    clipBehavior: Clip.antiAlias,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(22))),
    builder: (sheet) => SingleChildScrollView(
      child: RenewPosterBody(
        owner: owner,
        shopName: ctx?.tenant.name,
        lock: lock,
        payOn: payOn,
        onClose: () => Navigator.of(sheet).pop(),
        onRenew: () {
          Navigator.of(sheet).pop();
          unawaited(_openRenew(context));
        },
        onCompare: () {
          Navigator.of(sheet).pop();
          unawaited(_openRenew(context));
        },
      ),
    ),
  );
}

/// Run [action] unless the shop is locked; locked, the poster opens instead
/// and the action is never started (nothing is built or queued).
void guardPlanLock(BuildContext context, WidgetRef ref, VoidCallback action) {
  if (currentPlanLock(ref).locked) {
    unawaited(showRenewPoster(context, ref));
    return;
  }
  action();
}

/// For an action that is about to start an entry: true (and the poster
/// opens) while the shop is locked, so the caller stops there.
bool isPlanLockedOrPoster(BuildContext context, WidgetRef ref) {
  if (!currentPlanLock(ref).locked) return false;
  unawaited(showRenewPoster(context, ref));
  return true;
}

/// What a refused Save says when the plan has ended.
const String kPlanEndedNotSaved = 'Not saved: the plan has ended';

/// The ONE place an entry screen's failed Save goes first. A plan-ended
/// refusal (PLAN_ENDED / PLAN-03): the poster opens (through the listener,
/// once), a plain "Not saved: the plan has ended" shows, and this returns
/// true so the caller stops with the form exactly as typed. Anything else
/// returns false and the caller keeps its own wording (a transport failure
/// still says it may have saved).
bool planEndedSaveFailure(BuildContext context, Object? error) {
  final raw = error?.toString();
  if (!isPlanEndedText(raw)) return false;
  announcePlanEnded('PLAN-03', raw);
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text(kPlanEndedNotSaved), behavior: SnackBarBehavior.floating),
    );
  }
  return true;
}

/// Wraps an entry screen (new or edit). Decided ONCE when the screen opens:
/// locked, the screen is not built at all and the poster stands in its
/// place; closing it goes back. Not locked: [child] exactly as it was. A lock
/// that drops in later never throws away work in progress.
class PlanLockGate extends ConsumerStatefulWidget {
  const PlanLockGate({super.key, required this.child});
  final Widget child;
  @override
  ConsumerState<PlanLockGate> createState() => _PlanLockGateState();
}

class _PlanLockGateState extends ConsumerState<PlanLockGate> {
  late final bool _locked = currentPlanLock(ref).locked;

  @override
  Widget build(BuildContext context) => _locked ? const PlanLockedScreen() : widget.child;
}

/// What an entry screen shows instead of itself when it opens while the shop
/// is locked (entry screens check once, in their own State:
/// `late final bool _planLocked = currentPlanLock(ref).locked;` and
/// `if (_planLocked) return const PlanLockedScreen();` first in build).
class PlanLockedScreen extends ConsumerStatefulWidget {
  const PlanLockedScreen({super.key});

  @override
  ConsumerState<PlanLockedScreen> createState() => _PlanLockedScreenState();
}

class _PlanLockedScreenState extends ConsumerState<PlanLockedScreen> {
  @override
  void initState() {
    super.initState();
    // A "could not read" from an earlier try is asked again now.
    // (After the first frame: a provider is not changed while the tree builds.)
    final cached = ref.read(onlinePaymentAvailableProvider);
    if (cached.hasValue && cached.value == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.invalidate(onlinePaymentAvailableProvider);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctx = ref.watch(tenantContextProvider).valueOrNull;
    final owner = ctx?.isOwner ?? false;
    // Owners only, as on the poster: "Renew now" when paying online is on,
    // "Contact us to renew" otherwise (and while the answer is not in).
    final payOn = owner && ref.watch(onlinePaymentAvailableProvider).valueOrNull == true;
    void close() => Navigator.of(context).maybePop();
    return Scaffold(
      key: const Key('plan-lock-gate'),
      backgroundColor: _paper,
      body: SafeArea(
        child: SingleChildScrollView(
          child: RenewPosterBody(
            owner: owner,
            shopName: ctx?.tenant.name,
            lock: currentPlanLock(ref),
            payOn: payOn,
            onClose: close,
            onRenew: () => unawaited(_openRenew(context)),
            onCompare: () => unawaited(_openRenew(context)),
          ),
        ),
      ),
    );
  }
}

/// The small lock in the top-right corner of a locked action. Nothing while
/// the shop is not locked.
class LockBadge extends ConsumerWidget {
  const LockBadge({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locked = ref.watch(planLockProvider).valueOrNull?.locked ?? false;
    if (!locked) return child;
    return Semantics(
      hint: 'locked: plan ended',
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          child,
          Positioned(
            right: -4,
            top: -4,
            child: Container(
              key: const Key('lock-badge'),
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                color: Bl.ink,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2),
              ),
              child: const Icon(LucideIcons.lock, size: 9, color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }
}

/// Mounted once under the app: re-reads the lock when the app comes back
/// to the front, and on a PLAN-03 refusal re-reads it and opens the poster.
class PlanLockListener extends ConsumerStatefulWidget {
  const PlanLockListener({super.key, required this.child});
  final Widget child;
  @override
  ConsumerState<PlanLockListener> createState() => _PlanLockListenerState();
}

class _PlanLockListenerState extends ConsumerState<PlanLockListener> with WidgetsBindingObserver {
  StreamSubscription<void>? _sub;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = planEndedEvents.listen((_) => _onEnded());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) ref.invalidate(planLockProvider);
  }

  Future<void> _onEnded() async {
    // Taken BEFORE the first await: two refusals arriving together (a save
    // and its follow-up) open one poster, not two. The second one must not
    // re-read either: invalidating a read in flight leaves its future waiting
    // for ever, and the flag with it.
    if (_showing) return;
    _showing = true;
    ref.invalidate(planLockProvider);
    try {
      try {
        // Bounded: a read that never answers (offline, or invalidated by a
        // resume meanwhile) must not keep the poster from ever opening.
        await ref.read(planLockProvider.future).timeout(const Duration(seconds: 12));
      } catch (_) {
        /* open: the poster still explains the refusal */
      }
      if (!mounted) return;
      final nav = appNavigatorKey.currentState?.overlay?.context;
      if (nav == null || !nav.mounted) return;
      await showRenewPoster(nav, ref);
    } finally {
      _showing = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
