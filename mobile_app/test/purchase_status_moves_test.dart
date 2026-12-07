// A received purchase has no Mark pending / Mark ordered (labels only, no
// stock moves back); purchases not yet received keep them. A status change
// the server refuses shows the server's reason with its support code.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/features/purchases/presentation/purchase_detail_screen.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'shop_sync_settings_test.dart' show ctxFor;

/// The menu only asks whether the phone is online.
class _OnlineApi implements MoneyActionsApi {
  @override
  Future<bool> isOnline() async => true;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Purchase p(String status) => Purchase(
      id: 'abcdef12-0000-0000-0000-000000000000',
      supplierName: 'Ravi Traders',
      totalAmount: 1200,
      date: '2026-12-01',
      status: status);

  final kebab = find.byWidgetPredicate(
      (w) => w is BlRoundButton && w.label == 'Purchase actions');
  final writes = <String>[];
  Object? fail;

  Future<void> pump(WidgetTester t, Purchase purchase, {List<String> roles = const ['OWNER']}) async {
    writes.clear();
    t.view.physicalSize = const Size(1080, 3200);
    t.view.devicePixelRatio = 2.7;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => ctxFor(roles)),
        moneyActionsProvider.overrideWithValue(_OnlineApi()),
        purchaseStatusWriterProvider.overrideWithValue((id, status) async {
          writes.add(status);
          if (fail != null) throw fail!;
        }),
      ],
      child: MaterialApp(home: PurchaseDetailScreen(purchase: purchase)),
    ));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
  }

  Future<void> openMenu(WidgetTester t) async {
    await t.tap(kebab);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
  }

  tearDown(() => fail = null);

  testWidgets('received: the menu has no Mark pending / Mark ordered', (t) async {
    await pump(t, p('RECEIVED'));
    await openMenu(t);
    expect(find.text('Delete purchase'), findsOneWidget);
    expect(find.text('Mark pending'), findsNothing);
    expect(find.text('Mark ordered'), findsNothing);
  });

  testWidgets('received, staff without the edit right: no empty menu', (t) async {
    await pump(t, p('RECEIVED'), roles: const ['DRIVER']);
    expect(kebab, findsNothing);
  });

  testWidgets('ordered: Mark pending is still offered', (t) async {
    await pump(t, p('ORDERED'));
    expect(find.text('Mark pending'), findsOneWidget);
    expect(find.text('Mark received'), findsOneWidget);
  });

  testWidgets('a refused status change shows the server reason and DB-06', (t) async {
    fail = PostgrestException(
        message: 'To cancel a purchase, delete it. Deleting takes its stock back out.',
        code: 'P0001');
    await pump(t, p('ORDERED'));
    await t.tap(find.text('Mark pending'));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(writes, ['PENDING']);
    expect(find.text('DB-06'), findsOneWidget);
    expect(find.text('Not saved'), findsOneWidget);
    expect(find.textContaining('To cancel a purchase, delete it'), findsOneWidget);
  });
}
