// Google sign-in that is refused or fails is said in plain words, and only
// when it was tried.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/auth/presentation/login_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// The mark on disk, in memory; [at] is when Google was pressed.
class _Tried extends GoogleTried {
  DateTime? at;
  @override
  Future<void> mark() async => at = DateTime.now();
  @override
  Future<void> clear() async => at = null;
  @override
  Future<bool> recently() async => at != null && DateTime.now().difference(at!) < GoogleTried.window;
}

void main() {
  late StreamController<AuthState> events;
  late StreamController<Uri> links;
  late _Tried tried;

  Future<void> open(WidgetTester tester, {bool pressed = true}) async {
    events = StreamController<AuthState>.broadcast();
    links = StreamController<Uri>.broadcast();
    tried = _Tried()..at = pressed ? DateTime.now() : null;
    addTearDown(events.close);
    addTearDown(links.close);
    tester.view.physicalSize = const Size(1800, 3600);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authEventsProvider.overrideWithValue(events.stream),
        returnLinksProvider.overrideWithValue(() => links.stream),
        googleTriedProvider.overrideWithValue(tried),
      ],
      child: const MaterialApp(home: LoginScreen()),
    ));
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('a refused return link, said once and the mark cleared', (tester) async {
    await open(tester);
    events.addError(const AuthException('access_denied', code: 'access_denied'));
    await settle(tester);
    expect(find.text(kGoogleFailed), findsOneWidget);
    expect(find.textContaining('access_denied'), findsNothing);
    expect(tried.at, isNull);
  });

  testWidgets('no internet on the return', (tester) async {
    await open(tester);
    events.addError(AuthRetryableFetchException());
    await settle(tester);
    expect(find.text(kGoogleNoInternet), findsOneWidget);
  });

  testWidgets('words about a session or a refresh are still said when tried', (tester) async {
    await open(tester);
    events.addError(const AuthException('Unable to create session, refresh the page'));
    await settle(tester);
    expect(find.text(kGoogleFailed), findsOneWidget);
  });

  testWidgets('a refusal only in the query', (tester) async {
    await open(tester);
    links.add(Uri.parse('com.ledgrpro.app://login-callback?error=access_denied&error_description=No'));
    await settle(tester);
    expect(find.text(kGoogleFailed), findsOneWidget);
  });

  testWidgets('nothing tried: a foreign link or an old sign-in says nothing', (tester) async {
    await open(tester, pressed: false);
    events.addError(const AuthException('Code verifier could not be found in local storage.'));
    events.addError(AuthRetryableFetchException());
    links.add(Uri.parse('com.ledgrpro.app://login-callback?error=access_denied'));
    await settle(tester);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('tried long ago counts as not tried', (tester) async {
    await open(tester, pressed: false);
    tried.at = DateTime.now().subtract(GoogleTried.window + const Duration(seconds: 1));
    events.addError(const AuthException('access_denied'));
    await settle(tester);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a success clears the mark', (tester) async {
    await open(tester);
    final user = User(id: 'u', appMetadata: const {}, userMetadata: const {}, aud: 'a', createdAt: '2026-01-01');
    events.add(AuthState(AuthChangeEvent.signedIn, Session(accessToken: 'a', tokenType: 'bearer', user: user)));
    await settle(tester);
    expect(tried.at, isNull);
  });

  test('which addresses the query rule reads', () {
    expect(refusedInQuery(Uri.parse('com.ledgrpro.app://login-callback?code=x')), isFalse);
    expect(refusedInQuery(Uri.parse('com.ledgrpro.app://login-callback#error_description=No')), isFalse);
    expect(refusedInQuery(Uri.parse('https://example.com/?error=x')), isFalse);
  });
}
