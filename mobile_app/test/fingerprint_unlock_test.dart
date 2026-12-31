import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';
import 'package:mobile_app/core/auth/biometric_service.dart';

class _Auth extends Fake implements LocalAuthentication {
  _Auth(this.answer);
  final Object answer;
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName != #authenticate) return super.noSuchMethod(i);
    final a = answer;
    return a is bool ? Future<bool>.value(a) : Future<bool>.error(a);
  }
}

void main() {
  test('the start screen stays white, and black in dark mode', () {
    for (final (folder, colour) in [('values', 'white'), ('values-night', 'black')]) {
      final styles = File('android/app/src/main/res/$folder/styles.xml').readAsStringSync();
      expect('<item name="android:colorBackground">@android:color/$colour</item>'.allMatches(styles).length, 2,
          reason: folder);
    }
  });

  test('the prompt and the recent-apps card say bookledger', () {
    for (final f in ['lib/core/auth/biometric_service.dart', 'lib/main.dart']) {
      expect(File(f).readAsStringSync(), isNot(matches(RegExp(r"(signInTitle|title): '[^']*(Ledgr|StockMate)"))), reason: f);
    }
  });

  test('a failure keeps the reason to show', () async {
    final s = BiometricService(_Auth(PlatformException(code: 'NotEnrolled', message: 'No fingerprint is set up.')));
    expect(await s.authenticate(), isFalse);
    expect(s.failure, 'No fingerprint is set up.');
  });

  test('a failure without words shows the code', () async {
    final s = BiometricService(_Auth(PlatformException(code: 'NotAvailable')));
    expect(await s.authenticate(), isFalse);
    expect(s.failure, 'NotAvailable');
  });

  test('cancelled or passed: nothing to show', () async {
    for (final ok in [false, true]) {
      final s = BiometricService(_Auth(ok));
      expect(await s.authenticate(), ok);
      expect(s.failure, isNull);
    }
  });

  // local_auth needs a FragmentActivity, and on Android 8 and older an
  // AppCompat theme behind its dialog.
  test('the Android activity and themes are what the plugin needs', () {
    final activity = Directory('android/app/src/main/kotlin')
        .listSync(recursive: true)
        .whereType<File>()
        .firstWhere((f) => f.path.endsWith('MainActivity.kt'))
        .readAsStringSync();
    expect(activity, contains('class MainActivity : FlutterFragmentActivity()'));
    for (final dir in ['values', 'values-night']) {
      final xml = File('android/app/src/main/res/$dir/styles.xml').readAsStringSync();
      expect(RegExp('parent="Theme\\.AppCompat[^"]*NoActionBar"').allMatches(xml).length, 2, reason: dir);
    }
  });
}
