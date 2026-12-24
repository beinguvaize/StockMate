import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// A login the shop switched off or removed (20270212 / 20270214).
///
/// Such a login cannot read its own users row, so the app cannot tell
/// "switched off" from "no shop" by reading it. The server answers for the
/// caller only: my_login_state() -> ACTIVE | OFF | REMOVED | NONE.
/// Switching a login off also bans it (edge function login-access), so a new
/// sign-in is refused with Supabase's "banned" error: same words.

const String loginOffWords = 'This login is switched off. Ask the shop owner to switch it back on.';

enum LoginState { active, off, removed, none }

LoginState parseLoginState(Object? v) {
  switch (v) {
    case 'ACTIVE':
      return LoginState.active;
    case 'OFF':
      return LoginState.off;
    case 'REMOVED':
      return LoginState.removed;
    default:
      return LoginState.none;
  }
}

/// Supabase refuses a banned user's sign-in with code user_banned.
bool isBannedError(Object? e) {
  if (e is AuthException) {
    if ((e.code ?? '').toLowerCase() == 'user_banned') return true;
    return RegExp(r'\buser is banned\b', caseSensitive: false).hasMatch(e.message);
  }
  return e != null && RegExp(r'\buser is banned\b', caseSensitive: false).hasMatch(e.toString());
}

/// The caller's login state; any failure (offline, old server) is none, logged.
Future<LoginState> readLoginState(Future<Object?> Function() rpc) async {
  try {
    return parseLoginState(await rpc());
  } catch (e) {
    debugPrint('[auth] my_login_state failed: $e');
    return LoginState.none;
  }
}

/// Read when the shop context came back empty (the no-shop screen).
final loginStateProvider = FutureProvider.autoDispose<LoginState>((ref) {
  return readLoginState(() => supabase.rpc('my_login_state').timeout(const Duration(seconds: 12)));
});
