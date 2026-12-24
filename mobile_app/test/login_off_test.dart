import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:mobile_app/core/auth/login_off_screen.dart';
import 'package:mobile_app/core/auth/login_state.dart';
import 'package:mobile_app/core/auth/phone_auth.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';

void main() {
  test('my_login_state answers map to the four states; anything else is none', () {
    expect(parseLoginState('ACTIVE'), LoginState.active);
    expect(parseLoginState('OFF'), LoginState.off);
    expect(parseLoginState('REMOVED'), LoginState.removed);
    expect(parseLoginState('NONE'), LoginState.none);
    expect(parseLoginState(null), LoginState.none);
    expect(parseLoginState('weird'), LoginState.none);
  });

  test('a failed read is none, never a crash', () async {
    expect(await readLoginState(() async => 'OFF'), LoginState.off);
    expect(await readLoginState(() async => throw Exception('offline')), LoginState.none);
  });

  test("Supabase's banned error reads as the off words (password and WhatsApp code)", () {
    const banned = AuthException('User is banned', statusCode: '400', code: 'user_banned');
    expect(isBannedError(banned), isTrue);
    expect(isBannedError(const AuthException('User is banned')), isTrue);
    expect(isBannedError(const AuthException('Invalid login credentials')), isFalse);
    expect(loginErrorMessage(banned), loginOffWords);
    final otp = describeOtpError(banned);
    expect(otp.code, 'LOGIN_OFF');
    expect(otp.message, loginOffWords);
    expect(loginErrorMessage(const AuthException('Invalid login credentials')),
        'Wrong email or password. Please try again.');
  });

  testWidgets('the off screen says so and signs out', (tester) async {
    var signedOut = false;
    await tester.pumpWidget(MaterialApp(home: LoginOffScreen(onSignOut: () async => signedOut = true)));
    expect(find.text('This login is switched off'), findsOneWidget);
    expect(find.text(loginOffWords), findsOneWidget);
    await tester.tap(find.text('Sign out'));
    await tester.pump();
    expect(signedOut, isTrue);
  });

  testWidgets('a removed login gets the removed words, same way out', (tester) async {
    var signedOut = false;
    await tester.pumpWidget(MaterialApp(home: LoginOffScreen(removed: true, onSignOut: () async => signedOut = true)));
    expect(find.text('This account no longer has access'), findsOneWidget);
    expect(find.text(loginRemovedWords), findsOneWidget);
    expect(find.text(loginOffWords), findsNothing);
    await tester.tap(find.text('Sign out'));
    await tester.pump();
    expect(signedOut, isTrue);
  });

  test('sign out offline still clears this device; nothing is thrown', () async {
    var local = 0;
    await signOutEvenOffline(() async => throw Exception('offline'), () async => local++);
    expect(local, 1);
    await signOutEvenOffline(() async {}, () async => local++);
    expect(local, 1);
    await signOutEvenOffline(() async => throw Exception('offline'), () async => throw Exception('disk'));
  });
}
