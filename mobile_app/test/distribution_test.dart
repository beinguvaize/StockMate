import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/update/auto_updater.dart';
import 'package:mobile_app/core/update/distribution.dart';

void main() {
  group('parseDistribution', () {
    test('only "play" makes a Play build', () {
      expect(parseDistribution('play'), Distribution.play);
      expect(parseDistribution(' PLAY '), Distribution.play);
    });

    test('anything else is the GitHub APK, so a typo keeps the updater on', () {
      for (final raw in ['', 'github', 'plays', 'store', 'google']) {
        expect(parseDistribution(raw), Distribution.github, reason: raw);
      }
    });

    test('only the GitHub APK may update itself', () {
      expect(selfUpdateAllowedFor(Distribution.github), isTrue);
      expect(selfUpdateAllowedFor(Distribution.play), isFalse);
    });

    test('a plain build (no --dart-define) is the GitHub APK', () {
      // `flutter test` runs with no DISTRIBUTION define, exactly like the
      // `flutter build apk --release` that cuts mobile-v* releases.
      expect(kDistributionDefine, isEmpty);
      expect(kDistribution, Distribution.github);
      expect(AutoUpdater.instance.enabled, isTrue);
    });
  });

  testWidgets('a disabled updater does nothing at all — no toast, no dialog',
      (tester) async {
    final u = AutoUpdater.instance;
    addTearDown(() => u.enabled = true);
    u.enabled = false;

    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      })),
    ));

    // verbose: true would normally toast "Checking for updates…" at once.
    await u.checkForUpdate(ctx, verbose: true);
    await tester.pump();

    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  });

  group('Android wiring', () {
    // Paths are relative to mobile_app/, where `flutter test` runs.
    test('the Play overlay removes the install permissions', () {
      final xml = File('android/app/src/play/AndroidManifest.xml').readAsStringSync();
      for (final p in [
        'android.permission.REQUEST_INSTALL_PACKAGES',
        'android.permission.INSTALL_PACKAGES',
        'android.permission.WRITE_EXTERNAL_STORAGE',
        'android.permission.READ_EXTERNAL_STORAGE',
      ]) {
        expect(
          RegExp('android:name="${RegExp.escape(p)}"\\s+tools:node="remove"')
              .hasMatch(xml),
          isTrue,
          reason: '$p must be removed from the Play build',
        );
      }
    });

    test('Gradle reads the same DISTRIBUTION switch and applies the overlay', () {
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('dartDefines["DISTRIBUTION"]'));
      expect(gradle, contains('"play"'));
      expect(gradle, contains('src/play/AndroidManifest.xml'));
    });

    test('R8 shrinks the Play bundle only', () {
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('isMinifyEnabled = isPlayBuild'));
      expect(File('android/app/proguard-rules.pro').readAsStringSync(), contains('LineNumberTable'));
    });

    test('the GitHub APK keeps its install permission in the main manifest', () {
      final xml = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(xml, contains('android.permission.REQUEST_INSTALL_PACKAGES'));
    });
  });
}
