// The phone's "Invoice Template" switches save where the bill is drawn from:
// business_profile.bill_settings, one key at a time.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/settings/data/bill_settings_store.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/presentation/invoice_template_screen.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';

class FakeRow {
  Object? settings;
  bool exists = true, refuse = false;
  int writes = 0;
  FakeRow(this.settings);

  BillSettingsStore get store => BillSettingsStore(
        read: (_) async {
          final now = settings;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return exists ? (settings: now) : null;
        },
        write: (_, next) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          if (refuse) return false;
          writes++;
          settings = next;
          return true;
        },
      );
}

void main() {
  test('only the changed key moves; the web\'s other choices stay', () async {
    final row = FakeRow({'show_upi': true, 'paper_width': '58', 'bill_title': 'Order slip', 'labels': {'phone': 'Call'}});
    await row.store.setKey('t1', 'show_upi', false);
    expect(row.settings, {'show_upi': false, 'paper_width': '58', 'bill_title': 'Order slip', 'labels': {'phone': 'Call'}});
  });

  test('a shop that never saved any starts with just this one', () async {
    final row = FakeRow(null);
    await row.store.setKey('t1', 'show_phone', false);
    expect(row.settings, {'show_phone': false});
  });

  test('two quick taps both stay', () async {
    final row = FakeRow(<String, dynamic>{});
    final store = row.store;
    await Future.wait([store.setKey('t1', 'show_phone', false), store.setKey('t1', 'show_address', false)]);
    expect(row.settings, {'show_phone': false, 'show_address': false});
  });

  test('a save the server did not take is an error, and the next one still runs', () async {
    final row = FakeRow(<String, dynamic>{})..refuse = true;
    final store = row.store;
    await expectLater(store.setKey('t1', 'show_phone', false), throwsStateError);
    row.refuse = false;
    await store.setKey('t1', 'show_address', false);
    expect(row.settings, {'show_address': false});
  });

  test('no profile, or settings that are not an object, are never overwritten', () async {
    final gone = FakeRow(null)..exists = false;
    await expectLater(gone.store.setKey('t1', 'show_phone', false), throwsStateError);
    final odd = FakeRow('text');
    await expectLater(odd.store.setKey('t1', 'show_phone', false), throwsStateError);
    expect((gone.writes, odd.writes, odd.settings), (0, 0, 'text'));
  });

  group('the screen', () {
    Future<void> open(WidgetTester tester, FakeRow row) async {
      tester.view.physicalSize = const Size(1200, 3200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => TenantContext(
                userProfile: UserProfile(id: 'u1', email: '', name: 'A', roles: ['OWNER'], tenantId: 't1'),
                tenant: const Tenant(id: 't1', name: 'Sample Traders', slug: 's', plan: 'GROWTH', status: 'ACTIVE'),
              )),
          businessProfileProvider.overrideWith((ref) async =>
              BusinessProfile.fromJson({'tenant_id': 't1', 'name': 'Sample Traders', 'phone': '0000000000', 'bill_settings': row.settings})),
        ],
        child: MaterialApp(
          home: Consumer(builder: (context, ref, _) {
            ref.watch(tenantContextProvider);
            return InvoiceTemplateScreen(store: row.store);
          }),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('shows what the web saved and saves a tap into bill_settings', (tester) async {
      final row = FakeRow({'show_phone': false, 'paper_width': '58'});
      await open(tester, row);
      expect(find.text('7 of 8 on'), findsOneWidget);
      expect(find.textContaining('0000000000'), findsNothing);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pumpAndSettle();
      expect(row.settings, {'show_phone': false, 'paper_width': '58', 'show_upi': false});
      expect(find.text('6 of 8 on'), findsOneWidget);
    });

    testWidgets('a refused save says so and puts the switch back', (tester) async {
      final row = FakeRow(<String, dynamic>{})..refuse = true;
      await open(tester, row);
      await tester.tap(find.bySemanticsLabel('UPI QR'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('May not have saved'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('8 of 8 on'), findsOneWidget);
    });
  });
}
