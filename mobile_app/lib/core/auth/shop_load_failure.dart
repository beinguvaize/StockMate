import 'package:mobile_app/core/database/sync_errors.dart' show classifyFailure, FailureKind;
import 'package:supabase_flutter/supabase_flutter.dart' show Session;

/// The words on the "no shop loaded" screen. The server did not answer:
/// "Couldn't reach the server". It answered with a refusal (an expired or
/// refused sign-in, RLS): "Couldn't check your sign-in", in its own words,
/// not "couldn't reach" and not "no account". Nothing failed and still no
/// shop: the server said there is none.
({String title, String body}) contactAdminWording(Object? failure) {
  if (failure == null) {
    return (
      title: 'No Business Account',
      body: "We couldn't load your workspace. This usually clears up with a retry — sometimes the session needs a moment to settle.",
    );
  }
  if (classifyFailure(failure) == FailureKind.transport) {
    return (
      title: "Couldn't reach the server",
      body: 'Nothing was changed. This is not about your account or your plan: the server did not answer in time. Try again in a moment.',
    );
  }
  return (
    title: "Couldn't check your sign-in",
    body: 'Nothing was changed. The server answered, but it would not confirm who you are. Try again, or sign out and sign in again.',
  );
}

/// Read the shop again by itself? Only when the last read failed because the
/// server did not answer, no shop is loaded, and auth now holds a session it
/// did not hold before or has just refreshed (a new access token).
bool reloadShopAfterRefresh({
  required Object? failure,
  required bool shopLoaded,
  required Session? session,
  required Session? before,
}) {
  if (failure == null || shopLoaded || session == null) return false;
  if (classifyFailure(failure) != FailureKind.transport) return false;
  return before == null || before.accessToken != session.accessToken;
}

