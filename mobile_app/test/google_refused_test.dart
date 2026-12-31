// Google sign-in that is refused or fails is said in plain words.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/auth/presentation/login_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  Future<StreamController<AuthState>> open(WidgetTester tester) async {
    final events = StreamController<AuthState>.broadcast();
    addTearDown(events.close);
    tester.view.physicalSize = const Size(1800, 3600);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [authEventsProvider.overrideWithValue(events.stream)],
      child: const MaterialApp(home: LoginScreen()),
    ));
    await tester.pump(const Duration(seconds: 1));
    return events;
  }

  testWidgets('a refused return link', (tester) async {
    final events = await open(tester);
    events.addError(const AuthException('access_denied', code: 'access_denied'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(kGoogleFailed), findsOneWidget);
    expect(find.textContaining('access_denied'), findsNothing);
  });

  testWidgets('an old sign-in that could not be renewed is not called Google', (tester) async {
    final events = await open(tester);
    events.addError(const AuthException('Invalid Refresh Token: Refresh Token Not Found'));
    events.addError(AuthRetryableFetchException());
    events.addError(Exception('anything else'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(kGoogleFailed), findsNothing);
  });
}
