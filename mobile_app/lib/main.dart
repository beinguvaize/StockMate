import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_app/core/design/launch_logo.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mobile_app/core/auth/login_off_screen.dart';
import 'package:mobile_app/core/auth/login_state.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/auth/shop_load_failure.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/update/auto_updater.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/theme/colors.dart';
import 'package:mobile_app/core/theme/dimens.dart';
import 'package:mobile_app/core/theme/typography.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';
import 'package:mobile_app/features/auth/presentation/login_screen.dart';
import 'package:mobile_app/features/dashboard/presentation/dashboard_screen.dart';
import 'package:mobile_app/features/purchases/data/purchase_expiry.dart';
import 'package:mobile_app/features/settings/presentation/widgets/gst_notice.dart';
import 'package:mobile_app/features/shell/desktop_shell.dart';
import 'package:lucide_icons/lucide_icons.dart';

import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/discard_check.dart';
import 'package:mobile_app/core/sync/discard_dialogs.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:mobile_app/core/print/web_print_service.dart' show appNavigatorKey;
import 'package:mobile_app/core/utils/shop_text_style.dart';
import 'package:mobile_app/core/auth/offline_guard.dart';
import 'package:mobile_app/core/auth/shop_gate_screens.dart';

// Providers
final databaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(() => db.close());
  return db;
});

final syncServiceProvider = Provider<SyncService>((ref) {
  // Discard asks the server first, wherever it is pressed.
  final svc = AskingSyncService(
    ref.watch(databaseProvider),
    look: SupabaseServerLook(),
    onAsking: (end) => unawaited(showDiscardAsking(appNavigatorKey.currentContext, end)),
    onOutcome: (o) => unawaited(showDiscardOutcome(appNavigatorKey.currentContext, o)),
    // A purchase's expiry date goes on the batch the purchase made.
    transport: PurchaseExpiryTransport(
        SupabaseSyncTransport(), supabaseStampExpiry(() => supabase)),
  );
  ref.onDispose(svc.dispose);
  return svc;
});

/// What a second copy of the Android screen runs before it closes itself
/// (MainActivity.kt): nothing.
@pragma('vm:entry-point')
void secondCopy() {}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Timeout Supabase init — paused/slow project must not block runApp.
  // App shows splash immediately; auth state resolves once network comes up.
  try {
    await SupabaseConfig.initialize()
        .timeout(const Duration(seconds: 6));
  } catch (_) {
    // Init timed out or failed — proceed anyway. SessionProvider will
    // yield null session and show the LoginScreen.
  }

  final container = ProviderContainer();
  // Fire-and-forget background sync — do NOT await here.
  unawaited(container.read(syncServiceProvider).sync());
  // The offline cache is brought up to date once the shop is known
  // (realtimeSync.syncNow in the tenant gate), fetching only what changed.
  // Send error-log rows that waited offline; and again on every reconnect.
  ErrorReporter.instance.start();

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const LedgrApp(),
    ),
  );
}

class LedgrApp extends ConsumerStatefulWidget {
  const LedgrApp({super.key});

  @override
  ConsumerState<LedgrApp> createState() => _LedgrAppState();
}

class _LedgrAppState extends ConsumerState<LedgrApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Not in the foreground: the backstop stops re-downloading the lists.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      try {
        ref.read(realtimeSyncProvider).pause();
        // Waiting bills are only sent in the foreground.
        ref.read(billSenderProvider).background();
      } catch (_) {/* ignore — providers may not be ready before login */}
    }
    // When the user resumes the app after backgrounding (especially after
    // an offline trip), kick the sync engine. Cheap if queue is empty.
    if (state == AppLifecycleState.resumed) {
      try {
        // Forced: coming back to the app is when a cashier expects the
        // morning's offline bills to go, not after a backoff timer. Always,
        // however short the time away: this sends, it does not download.
        ref.read(syncServiceProvider).sync(force: true);
        // Waiting bills (send_bills_mode): sent now if their time ran out
        // while the app was away.
        ref.read(billSenderProvider).foreground();
        // One refresh, only when away 30 s or more (a dialog, the
        // notification shade or a quick app switch is not worth it), never
        // in manual mode: one probe for the lists and the offline cache, then
        // only the rows that changed, and only the screens that moved.
        final rt = ref.read(realtimeSyncProvider);
        if (rt.resume()) unawaited(rt.syncNow(cache: true));
      } catch (_) {/* ignore — providers may not be ready before login */}
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'bookledger',
      debugShowCheckedModeBanner: false,
      // WebPrintService mounts offscreen WebView via this navigator's overlay.
      navigatorKey: appNavigatorKey,
      // The offline limit and shop-status screens wait for a moment with no
      // dialog or sheet open (lib/core/auth/offline_guard.dart).
      navigatorObservers: [SafeMomentObserver()],
      builder: (_, child) => GstNotice(child: child!),
      theme: ThemeData(
        colorScheme: const ColorScheme(
          brightness: Brightness.light,
          // Filled Material surfaces get the logo orange and its navy ink.
          // AppColors.primary (#B45309) stays the token for brand-coloured
          // TEXT, where the logo orange is only 2.25:1.
          primary: AppColors.brandFill,
          onPrimary: AppColors.onBrandFill,
          primaryContainer: AppColors.primaryContainer,
          onPrimaryContainer: AppColors.onPrimaryContainer,
          secondary: AppColors.secondary,
          onSecondary: Colors.white,
          secondaryContainer: AppColors.secondaryContainer,
          onSecondaryContainer: Color(0xFF1F2937),
          tertiary: Color(0xFF5b5f5a),
          onTertiary: Colors.white,
          tertiaryContainer: Color(0xFFd0d3cc),
          onTertiaryContainer: Color(0xFF575b56),
          error: AppColors.error,
          onError: Colors.white,
          errorContainer: AppColors.errorContainer,
          onErrorContainer: Color(0xFF93000a),
          surface: AppColors.surface,
          onSurface: AppColors.onSurface,
          onSurfaceVariant: AppColors.onSurfaceVariant,
          outline: AppColors.outline,
          outlineVariant: AppColors.outlineVariant,
          // The dark card money sits on, so Material's own inverse surfaces
          // match the one the screens use rather than a grey of their own.
          inverseSurface: AppColors.surfaceInverse,
          onInverseSurface: AppColors.onSurfaceInverse,
          inversePrimary: AppColors.brandFill,
          surfaceTint: AppColors.primary,
        ),
        // Warm off-white, not pure white: a cold page under a warm orange
        // brand is the mismatch you notice without being able to name it.
        scaffoldBackgroundColor: AppColors.canvasWarm,
        useMaterial3: true,
        // The scale lives in AppText, not inline here: the screens reach for
        // it directly as well, and two copies of a type scale is how the app
        // ended up with twenty sizes. See lib/core/theme/typography.dart.
        textTheme: AppText.textTheme,
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.brandFill,
            foregroundColor: AppColors.onBrandFill,
            disabledBackgroundColor: AppColors.brandFill.withValues(alpha: 0.5),
            disabledForegroundColor: AppColors.onBrandFill.withValues(alpha: 0.6),
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: Gap.xl, vertical: 14),
            shape: const RoundedRectangleBorder(borderRadius: Radii.rMd),
            textStyle: AppText.label.copyWith(fontSize: 15),
          ),
        ),
        // Absent before, so all 32 OutlinedButton sites styled themselves.
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: AppColors.onSurface,
            side: const BorderSide(color: AppColors.outline),
            padding: const EdgeInsets.symmetric(horizontal: Gap.lg, vertical: 12),
            shape: const RoundedRectangleBorder(borderRadius: Radii.rMd),
            textStyle: AppText.label.copyWith(fontSize: 15),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.brandFill,
            foregroundColor: AppColors.onBrandFill,
            padding: const EdgeInsets.symmetric(horizontal: Gap.xl, vertical: 14),
            shape: const RoundedRectangleBorder(borderRadius: Radii.rMd),
            textStyle: AppText.label.copyWith(fontSize: 15),
          ),
        ),
        // 15 screens each declared this same iconTheme on their own AppBar.
        appBarTheme: AppBarTheme(
          backgroundColor: AppColors.canvasWarm,
          surfaceTintColor: Colors.transparent,
          foregroundColor: AppColors.onSurface,
          elevation: 0,
          scrolledUnderElevation: 0,
          iconTheme: const IconThemeData(color: AppColors.onSurface),
          titleTextStyle: AppText.heading,
        ),
        floatingActionButtonTheme: const FloatingActionButtonThemeData(
          backgroundColor: AppColors.brandFill,
          foregroundColor: AppColors.onBrandFill,
          elevation: 2,
        ),
        chipTheme: ChipThemeData(
          backgroundColor: AppColors.surfaceContainer,
          selectedColor: AppColors.primaryContainer,
          side: const BorderSide(color: AppColors.outlineVariant),
          shape: const RoundedRectangleBorder(borderRadius: Radii.rPill),
          labelStyle: AppText.label.copyWith(fontWeight: FontWeight.w500),
        ),
        dividerTheme: const DividerThemeData(
          color: AppColors.outlineVariant, thickness: 1, space: 1),
        dialogTheme: DialogThemeData(
          backgroundColor: AppColors.canvasWarm,
          surfaceTintColor: Colors.transparent,
          shape: const RoundedRectangleBorder(borderRadius: Radii.rLg),
          titleTextStyle: AppText.heading,
          contentTextStyle: AppText.body.copyWith(color: AppColors.onSurfaceVariant),
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: AppColors.onSurface,
          contentTextStyle: AppText.body.copyWith(color: AppColors.canvas),
          behavior: SnackBarBehavior.floating,
          shape: const RoundedRectangleBorder(borderRadius: Radii.rSm),
        ),
        cardTheme: CardThemeData(
          color: AppColors.surface,
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
          margin: EdgeInsets.zero,
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: AppColors.surfaceContainer,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: AppColors.outlineVariant),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: AppColors.outlineVariant),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: AppColors.primary, width: 2),
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: AppColors.primary,
            textStyle: GoogleFonts.manrope(fontWeight: FontWeight.w600),
          ),
        ),
      ),
      home: const AuthGateScreen(),
    );
  }
}

/// Auth gate — decides which screen to show based on session + tenant state.
class AuthGateScreen extends ConsumerWidget {
  const AuthGateScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessionAsync = ref.watch(sessionProvider);

    return sessionAsync.when(
      data: (session) {
        if (session == null) {
          return const LoginScreen();
        }
        // Session exists — check tenant context
        return const _TenantGate();
      },
      loading: () => const _SplashScreen(),
      // sessionProvider no longer surfaces refresh errors, so this is only a
      // provider that failed outright. Even then the question is whether a
      // session is held, not whether something threw.
      error: (_, _) => supabase.auth.currentSession != null
          ? const _TenantGate()
          : const LoginScreen(),
    );
  }
}

bool get _isDesktop {
  if (kIsWeb) return false;
  return Platform.isMacOS || Platform.isWindows || Platform.isLinux;
}

class _TenantGate extends ConsumerStatefulWidget {
  const _TenantGate();

  @override
  ConsumerState<_TenantGate> createState() => _TenantGateState();
}

class _TenantGateState extends ConsumerState<_TenantGate> {
  // After this many seconds still loading → show dashboard anyway
  static const _maxWaitSeconds = 6;
  bool _forceShow = false;
  Timer? _timer;
  String? _startedTenantId;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: _maxWaitSeconds), () {
      if (mounted) setState(() => _forceShow = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _launchTimer?.cancel();
    super.dispose();
  }

  Widget get _shell =>
      _isDesktop ? const DesktopShell() : const DashboardScreen();

  Timer? _launchTimer;

  /// The shell, once the launch animation has played out. Loading is often
  /// quicker than the animation; cutting it off halfway looks like a glitch.
  Widget get _dashboard {
    final left = LaunchLogo.remaining;
    if (left == Duration.zero ||
        MediaQuery.maybeDisableAnimationsOf(context) == true) {
      return _shell;
    }
    _launchTimer ??= Timer(left + const Duration(milliseconds: 20), () {
      _launchTimer = null;
      if (mounted) setState(() {});
    });
    return const _SplashScreen();
  }

  @override
  Widget build(BuildContext context) {
    final tenantAsync = ref.watch(tenantContextProvider);
    // The shop's Text style for name fields; loads beside the tenant and
    // never holds the screen (lib/core/utils/shop_text_style.dart).
    ref.watch(shopTextStyleProvider);
    // Watch userId — provider resolves null before session is ready on startup.
    // Only treat null ctx as "no business" when we KNOW userId is confirmed.
    final userId = ref.watch(userIdProvider);

    // A stall left the shop unread (a stored sign-in whose token could not
    // refresh, or a gateway 504): when auth refreshes the token later, read
    // the shop again by itself. Auth's storage, lock and refresh untouched.
    ref.listen(sessionProvider, (prev, next) {
      if (reloadShopAfterRefresh(
        failure: lastTenantContextFailure,
        shopLoaded: ref.read(tenantContextProvider).value != null,
        session: next.value,
        before: prev?.value,
      )) {
        ref.invalidate(tenantContextProvider);
      }
    });

    // Resolved — cancel timer, show appropriate screen
    if (tenantAsync.hasValue) {
      final ctx = tenantAsync.value;
      if (ctx == null && userId == null) {
        // tenantProvider resolved null before session loaded — keep waiting
        if (_forceShow) return _dashboard;
        return const _SplashScreen();
      }
      _timer?.cancel();
      if (ctx == null) return const _ContactAdminScreen();
      // Grace, not the bare end date: the web app keeps working through the
      // warning window, and locking the till seven days earlier than the
      // browser reads as an outage rather than a billing event.
      if (ctx.isTrialLapsed) return const TrialLapsedScreen();

      // Offline limit and shop status (phoff-05 … 07). Both wait for a safe
      // moment (no bill or dialog open) before they replace the app.
      final limit = ref.watch(offlineLimitProvider);
      if (limit.blocked != null && !limit.exempt) {
        return ShopStatusScreen(status: limit.blocked!);
      }
      if (limit.lockShown) return const OfflineLockScreen();

      // One-time-per-tenant: spin up realtime channel + pull-sync local cache.
      if (_startedTenantId != ctx.tenantId) {
        _startedTenantId = ctx.tenantId;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ref.read(realtimeSyncProvider).start(ctx.tenantId);
          // The shop's send_bills_mode timer (lib/core/sync/bill_sender.dart).
          ref.read(billSenderProvider);
          // The lists and the offline cache: in full the first time for this
          // shop, then only what changed.
          // ignore: unawaited_futures
          ref.read(realtimeSyncProvider).syncNow(cache: true);
          final outbox = ref.read(syncServiceProvider);
          // ignore: unawaited_futures
          outbox.sync();
          // Expiry dates of purchases the app was closed in the middle of.
          unawaited(recoverExpiries(outbox, ctx.tenantId));
          // Check GitHub Releases for a newer APK and prompt if found.
          // ignore: unawaited_futures
          AutoUpdater.instance.checkForUpdate(context);
        });
      }

      return _dashboard;
    }

    if (tenantAsync.hasError) {
      _timer?.cancel();
      return const _ContactAdminScreen();
    }

    // Still loading — show dashboard after timeout, splash before
    if (_forceShow) return _dashboard;
    return const _SplashScreen();
  }
}

class _SplashScreen extends StatelessWidget {
  const _SplashScreen();

  @override
  Widget build(BuildContext context) => const Scaffold(
        backgroundColor: Colors.white,
        body: Center(child: LaunchLogo()),
      );
}

class _ContactAdminScreen extends ConsumerWidget {
  const _ContactAdminScreen();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // No shop came back. Since 20270212 a switched-off login reads nothing,
    // so ask the server which it is (my_login_state, caller only).
    final state = ref.watch(loginStateProvider).value;
    if (state == LoginState.off) return const LoginOffScreen();
    if (state == LoginState.removed) return const LoginOffScreen(removed: true);
    // The load failed because the server did not answer (a stall), not
    // because the server said there is no shop: say that, not "No account".
    final failure = lastTenantContextFailure ?? ref.read(tenantContextProvider).error;
    final look = contactAdminWording(failure);
    return Scaffold(
      backgroundColor: AppColors.canvas,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: AppColors.info.withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(LucideIcons.alertCircle, color: AppColors.info, size: 40),
              ),
              const SizedBox(height: 20),
              Text(
                look.title,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: -0.5),
              ),
              const SizedBox(height: 8),
              Text(
                look.body,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.inkSecondary, fontSize: 14),
              ),
              const SizedBox(height: 32),
              ElevatedButton.icon(
                icon: const Icon(LucideIcons.refreshCw, size: 16),
                onPressed: () {
                  ref.invalidate(loginStateProvider);
                  ref.invalidate(tenantContextProvider);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.brandFill,
                  foregroundColor: AppColors.onBrandFill,
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                ),
                label: const Text('Retry'),
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () async => supabase.auth.signOut(),
                child: const Text('Sign Out'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
