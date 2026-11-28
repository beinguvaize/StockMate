import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/auth/data/auth_provider.dart';
import 'package:mobile_app/features/settings/data/backup_status.dart';
import 'package:mobile_app/features/settings/presentation/backup_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// The phone's fresh-backup notice: read-only, feature-detected, owner only.
const _tenant = 't-1';

Map<String, dynamic> _status({bool needs = true}) => {
      'tenant_id': _tenant,
      'needs_fresh_backup': needs,
      'last_backup_at': '2026-11-27T20:30:00Z',
      'last_restorable_at': needs ? null : '2026-11-28T10:42:00Z',
      'last_restorable_kind': needs ? null : 'download',
      'backups': [
        if (!needs)
          {'taken_at': '2026-11-28T10:42:00Z', 'kind': 'download', 'format': 2, 'ref': null, 'restorable': true},
        {'taken_at': '2026-11-27T20:30:00Z', 'kind': 'drive', 'format': 2, 'ref': 'f1', 'restorable': false},
        {'taken_at': '2026-11-26T16:10:00Z', 'kind': 'download', 'format': 2, 'ref': null, 'restorable': false},
      ],
    };

Future<int> _pump(WidgetTester t, Widget home,
    {Future<dynamic> Function()? answer, String? owner = _tenant, double width = 360}) async {
  t.view.physicalSize = Size(width, 800);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  var calls = 0;
  await t.pumpWidget(ProviderScope(
    overrides: [
      userIdProvider.overrideWith((ref) => 'u-1'),
      backupOwnerTenantProvider.overrideWith((ref) => owner),
      backupStatusCallProvider.overrideWith((ref) => (id) {
            calls++;
            return (answer ?? () async => _status())();
          }),
    ],
    child: MaterialApp(home: Scaffold(body: home)),
  ));
  await t.pumpAndSettle();
  return calls;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('readBackupStatus', () {
    test('a server without the function is "not here": null, no error', () async {
      expect(await readBackupStatus(() async => throw const PostgrestException(message: 'Could not find the function public.backup_status', code: 'PGRST202')), isNull);
      expect(await readBackupStatus(() async => throw const PostgrestException(message: 'function backup_status(uuid) does not exist', code: '42883')), isNull);
    });
    test('a non-owner refusal is "not here" too', () async {
      expect(await readBackupStatus(() async => throw const PostgrestException(message: 'RESTORE_FORBIDDEN: only the owner of this shop can do that', code: 'P0001')), isNull);
    });
    test('no internet gives the real reason', () async {
      final r = await readBackupStatus(() async => throw const SocketException('Failed host lookup'));
      expect(r!.status, isNull);
      expect(r.error, contains('Could not reach bookledger'));
    });
    test('a refusal names the server message', () async {
      final r = await readBackupStatus(() async => throw const PostgrestException(message: 'BACKUP_INVALID: no shop given', code: 'P0001'));
      expect(r!.error, contains('BACKUP_INVALID: no shop given'));
    });
    test('an unreadable answer says so', () async {
      final r = await readBackupStatus(() async => 'nope');
      expect(r!.error, contains('cannot read'));
    });
    test('reads the contract fields', () async {
      final r = await readBackupStatus(() async => _status());
      final s = r!.status!;
      expect(s.needsFreshBackup, isTrue);
      expect(s.backups, hasLength(2));
      expect(s.backups.first.isDrive, isTrue);
      expect(s.backups.every((b) => !b.restorable), isTrue);
      expect(s.hasOld, isTrue);
    });
  });

  test('card shows only when needed and not snoozed today', () {
    final now = DateTime(2026, 11, 28, 12);
    final yes = BackupStatusResult.ok(BackupStatus.fromJson(_status()));
    final no = BackupStatusResult.ok(BackupStatus.fromJson(_status(needs: false)));
    expect(showFreshBackupCard(yes, null, now: now), isTrue);
    expect(showFreshBackupCard(yes, '2026-11-28', now: now), isFalse);
    expect(showFreshBackupCard(yes, '2026-11-27', now: now), isTrue, reason: 'back the next day');
    expect(showFreshBackupCard(no, null, now: now), isFalse);
    expect(showFreshBackupCard(const BackupStatusResult.failed('x'), null, now: now), isFalse);
    expect(showFreshBackupCard(null, null, now: now), isFalse);
  });

  test('snooze key is per login and per shop', () {
    expect(backupSnoozeKey('u1', 't1'), isNot(backupSnoozeKey('u2', 't1')));
    expect(backupSnoozeKey('u1', 't1'), isNot(backupSnoozeKey('u1', 't2')));
  });

  test('times read like the drawing', () {
    final now = DateTime(2026, 11, 28, 18);
    expect(backupWhen(DateTime(2026, 11, 28, 16, 12), now: now), 'Today, 4:12 pm');
    expect(backupWhen(DateTime(2026, 11, 26, 21, 40), now: now), '26 Nov, 9:40 pm');
    expect(backupWhen(DateTime(2026, 11, 27, 0, 5), now: now), '27 Nov, 12:05 am');
    expect(backupWhen(DateTime(2025, 1, 3, 9, 0), now: now), '3 Jan 2025, 9:00 am');
  });

  group('Home card', () {
    testWidgets('owner, needs a backup: shown with both actions, one call', (t) async {
      final calls = await _pump(t, const FreshBackupHomeCard());
      expect(find.text('Download a new backup'), findsOneWidget);
      expect(find.text('Open on the web'), findsOneWidget);
      expect(find.text('Remind me tomorrow'), findsOneWidget);
      expect(calls, 1);
      expect(t.takeException(), isNull);
    });

    testWidgets('Remind me tomorrow hides it and stores the day on the device', (t) async {
      await _pump(t, const FreshBackupHomeCard());
      await t.tap(find.text('Remind me tomorrow'));
      await t.pumpAndSettle();
      expect(find.text('Download a new backup'), findsNothing);
      final p = await SharedPreferences.getInstance();
      expect(p.getString(backupSnoozeKey('u-1', _tenant)), dayKey(DateTime.now()));
    });

    testWidgets('snoozed yesterday: back today', (t) async {
      final y = DateTime.now().subtract(const Duration(days: 1));
      SharedPreferences.setMockInitialValues({backupSnoozeKey('u-1', _tenant): dayKey(y)});
      await _pump(t, const FreshBackupHomeCard());
      expect(find.text('Download a new backup'), findsOneWidget);
    });

    testWidgets('no function on the server (production today): nothing', (t) async {
      await _pump(t, const FreshBackupHomeCard(),
          answer: () async => throw const PostgrestException(message: 'Could not find the function', code: 'PGRST202'));
      expect(find.text('Download a new backup'), findsNothing);
    });

    testWidgets('a failure keeps the card hidden', (t) async {
      await _pump(t, const FreshBackupHomeCard(),
          answer: () async => throw const SocketException('down'));
      expect(find.text('Download a new backup'), findsNothing);
    });

    testWidgets('not the owner: no call at all', (t) async {
      final calls = await _pump(t, const FreshBackupHomeCard(), owner: null);
      expect(calls, 0);
      expect(find.text('Download a new backup'), findsNothing);
    });

    testWidgets('fresh backup exists: nothing', (t) async {
      await _pump(t, const FreshBackupHomeCard(), answer: () async => _status(needs: false));
      expect(find.text('Download a new backup'), findsNothing);
    });
  });

  group('Backup screen', () {
    for (final w in [320.0, 360.0, 412.0]) {
      testWidgets('lists backups with old-format marks at ${w}px', (t) async {
        await _pump(t, const BackupScreen(), width: w);
        expect(t.takeException(), isNull);
        expect(find.text('Old format · cannot be restored'), findsNWidgets(2));
        expect(find.text('Google Drive · nightly'), findsOneWidget);
        expect(find.text('Downloaded on the web'), findsOneWidget);
        expect(find.textContaining('This phone shows them only'), findsOneWidget);
        expect(find.text('Open on the web to download'), findsOneWidget);
        // The server gives no Drive connection, account or schedule: not shown.
        expect(find.text('Connected'), findsNothing);
      });
    }

    testWidgets('tapping an old backup explains it and changes nothing', (t) async {
      final calls = await _pump(t, const BackupScreen());
      await t.tap(find.text('Google Drive · nightly'));
      await t.pumpAndSettle();
      expect(find.text('Cannot be restored'), findsOneWidget);
      expect(find.textContaining('Your shop is exactly as it was', findRichText: true), findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      expect(find.text('Cannot be restored'), findsNothing);
      expect(calls, 1, reason: 'the sheet makes no call');
    });

    testWidgets('done state: green line, no dock, fresh row unmarked', (t) async {
      await _pump(t, const BackupScreen(), answer: () async => _status(needs: false));
      expect(find.byKey(const ValueKey('backup-done')), findsOneWidget);
      expect(find.textContaining('New backup saved'), findsOneWidget);
      expect(find.text('Download a new backup'), findsNothing);
      expect(find.text('Open on the web to download'), findsNothing);
      expect(find.text('Old format · cannot be restored'), findsNWidgets(2));
    });

    testWidgets('status cannot be read: the real reason and Try again', (t) async {
      var fail = true;
      await _pump(t, const BackupScreen(), answer: () async {
        if (fail) throw const SocketException('down');
        return _status();
      });
      expect(find.textContaining('Could not reach bookledger'), findsOneWidget);
      fail = false;
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(find.text('Old format · cannot be restored'), findsNWidgets(2));
    });
  });
}
