// The sign-in screen is made again after every sign-out. With the real link
// provider: it opens each time, and a return link is handled by the screen
// that is up, once.
import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/auth/presentation/login_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _Tried extends GoogleTried {
  int asked = 0;
  @override
  Future<void> clear() async {}
  @override
  Future<bool> recently() async {
    asked++;
    return true;
  }
}

void main() {
  testWidgets('opened three times; a refused link on the second is said once', (tester) async {
    MockStreamHandlerEventSink? link;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.app_links/messages'), (_) async => null);
    tester.binding.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel('com.llfbandit.app_links/events'),
        MockStreamHandler.inline(onListen: (_, sink) {
          link = sink;
        }));
    tester.view.physicalSize = const Size(1800, 3600);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    // As in the app: supabase_flutter listens for the whole run.
    final kept = AppLinks().uriLinkStream.listen((_) {});
    addTearDown(kept.cancel);
    final tried = _Tried();
    final signedIn = ValueNotifier(false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authEventsProvider.overrideWithValue(const Stream<AuthState>.empty()),
        googleTriedProvider.overrideWithValue(tried),
      ],
      child: MaterialApp(
          home: ValueListenableBuilder(
              valueListenable: signedIn,
              builder: (_, bool inside, __) => inside ? const Scaffold(body: Text('inside')) : const LoginScreen())),
    ));
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> outAndIn() async {
      signedIn.value = true;
      await settle();
      signedIn.value = false;
      await settle();
      expect(tester.takeException(), isNull);
      expect(find.text('Sign in'), findsWidgets);
    }

    await settle();
    await outAndIn();
    link!.success('com.ledgrpro.app://login-callback?error=access_denied');
    await settle();
    expect(find.text(kGoogleFailed), findsOneWidget);
    expect(tried.asked, 1);
    ScaffoldMessenger.of(tester.element(find.byType(LoginScreen))).removeCurrentSnackBar();
    await outAndIn();
    expect(find.text(kGoogleFailed), findsNothing);
    expect(tried.asked, 1);
  });

  testWidgets('links that cannot be listened to do not blank the screen', (tester) async {
    tester.view.physicalSize = const Size(1800, 3600);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authEventsProvider.overrideWithValue(const Stream<AuthState>.empty()),
        returnLinksProvider.overrideWithValue(() => throw StateError('no links')),
      ],
      child: const MaterialApp(home: LoginScreen()),
    ));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    expect(find.text('Sign in'), findsWidgets);
  });
}
