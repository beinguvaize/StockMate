import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SignOutScope;
import 'package:lucide_icons/lucide_icons.dart';
import 'package:mobile_app/core/auth/login_state.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/theme/colors.dart';

/// Words for a login the shop removed (same as the web).
const String loginRemovedWords =
    'This address has been removed from the shop it belonged to. If this was not intended, '
    'ask the owner to add this address again in Settings, Users & roles.';

/// Sign out, and never leave the person stuck on this screen: if the server
/// call fails (offline), the session on this device is cleared anyway
/// (SignOutScope.local needs no network). Logged, not swallowed.
Future<void> signOutEvenOffline(Future<void> Function() remote, Future<void> Function() local) async {
  try {
    await remote();
  } catch (e) {
    debugPrint('[auth] sign out failed, clearing this device only: $e');
    try {
      await local();
    } catch (e2) {
      debugPrint('[auth] local sign out failed too: $e2');
    }
  }
}

/// Shown when the signed-in login was switched off (my_login_state OFF) or
/// removed (REMOVED) by the shop. Nothing to retry: only the owner can
/// switch it back on or add it again.
class LoginOffScreen extends StatelessWidget {
  const LoginOffScreen({super.key, this.onSignOut, this.removed = false});

  /// Defaults to signing out of Supabase (this device only when offline);
  /// tests pass their own.
  final Future<void> Function()? onSignOut;

  /// Removed rather than switched off: other words, same way out.
  final bool removed;

  @override
  Widget build(BuildContext context) {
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
                  color: AppColors.danger.withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(LucideIcons.lock, color: AppColors.danger, size: 40),
              ),
              const SizedBox(height: 20),
              Text(
                removed ? 'This account no longer has access' : 'This login is switched off',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: -0.5),
              ),
              const SizedBox(height: 8),
              Text(
                removed ? loginRemovedWords : loginOffWords,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppColors.inkSecondary, fontSize: 14),
              ),
              const SizedBox(height: 32),
              ElevatedButton(
                onPressed: () async => (onSignOut ??
                    () => signOutEvenOffline(
                          () => supabase.auth.signOut(),
                          () => supabase.auth.signOut(scope: SignOutScope.local),
                        ))(),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.brandFill,
                  foregroundColor: AppColors.onBrandFill,
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                ),
                child: const Text('Sign out'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
