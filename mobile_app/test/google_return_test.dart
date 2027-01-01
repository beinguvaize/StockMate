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

  // Not singleTask: it would close the camera or the photo picker on a tap of
  // the app icon. MainActivity closes a second copy itself.
  test('one copy takes it, and Flutter does not also treat it as a page', () {
    expect(manifest, contains('android:launchMode="singleTop"'));
    expect(manifest, contains('android:taskAffinity=""'));
    expect(manifest, matches(RegExp(r'android:name="flutter_deeplinking_enabled"\s+android:value="false"')));
    final activity = File('android/app/src/main/kotlin/com/ledgr/mobile_app/MainActivity.kt').readAsStringSync();
    expect(activity, contains('older.onNewIntent(intent)'));
    // From another app's task it is brought by its id, and this one closes
    // only when it is seen in front.
    expect(manifest, contains('android.permission.REORDER_TASKS'));
    expect(activity, contains('moveTaskToFront(older.taskId, 0)'));
    expect(activity, contains('older.inFront -> closeFor(older)'));
    expect(activity, contains('moveToFront()'));
    expect(activity, contains('finishAndRemoveTask()'));
    // The second copy must not run the app before it closes.
    expect(activity, contains('if (secondCopy) "secondCopy"'));
    expect(File('lib/main.dart').readAsStringSync(), contains("@pragma('vm:entry-point')\nvoid secondCopy() {}"));
  });

  test('the Play manifest removes neither', () {
    final play = File('android/app/src/play/AndroidManifest.xml').readAsStringSync();
    expect(play, isNot(contains('intent-filter')));
    expect(play, isNot(contains('MainActivity')));
  });
}
