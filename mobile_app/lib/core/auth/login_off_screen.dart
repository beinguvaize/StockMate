import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:mobile_app/core/auth/login_state.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/theme/colors.dart';

/// Shown when the signed-in login was switched off by the shop (my_login_state
/// OFF). Nothing to retry: only the owner can switch it back on.
class LoginOffScreen extends StatelessWidget {
  const LoginOffScreen({super.key, this.onSignOut});

  /// Defaults to signing out of Supabase; tests pass their own.
  final Future<void> Function()? onSignOut;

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
              const Text(
                'This login is switched off',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: -0.5),
              ),
              const SizedBox(height: 8),
              const Text(
                loginOffWords,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppColors.inkSecondary, fontSize: 14),
              ),
              const SizedBox(height: 32),
              ElevatedButton(
                onPressed: () async => (onSignOut ?? () => supabase.auth.signOut())(),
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
