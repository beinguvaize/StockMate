// Google sign-in comes back to the app: the address login_screen.dart sends it
// to must be one the manifest answers. The Play build's manifest is merged
// over this one and takes nothing of it away.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
  final login = File('lib/features/auth/presentation/login_screen.dart').readAsStringSync();
  final to = Uri.parse(RegExp(r"redirectTo: '([^']+)'").firstMatch(login)![1]!);

  test('the return address has a VIEW filter a browser can open', () {
    final filter = RegExp(r'<intent-filter>(?:(?!</intent-filter>).)*?android:scheme=.*?</intent-filter>', dotAll: true)
        .firstMatch(manifest)![0]!;
    for (final part in [
      'android.intent.action.VIEW',
      'android.intent.category.DEFAULT',
      'android.intent.category.BROWSABLE',
      'android:scheme="${to.scheme}"',
      'android:host="${to.host}"',
    ]) {
      expect(filter, contains(part));
    }
  });

  // singleTask, not singleTop: with singleTop a link opened a second copy of
  // the app, two bill queues in one process.
  test('one copy takes it, and Flutter does not also treat it as a page', () {
    expect(manifest, contains('android:launchMode="singleTask"'));
    // With an empty affinity the old recent-apps card opened a second copy.
    expect(manifest, isNot(contains('android:taskAffinity=""')));
    expect(manifest, matches(RegExp(r'android:name="flutter_deeplinking_enabled"\s+android:value="false"')));
  });

  test('the Play manifest removes neither', () {
    final play = File('android/app/src/play/AndroidManifest.xml').readAsStringSync();
    expect(play, isNot(contains('intent-filter')));
    expect(play, isNot(contains('MainActivity')));
  });
}
