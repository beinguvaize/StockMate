// Every kind of change the phone can queue, once the server refused it: it is
// named for what it is, the reason is in plain words, and Discard says what
// discarding does.

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart';
import 'package:mobile_app/core/database/queued_change.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;

import 'support/fake_sync_transport.dart';

QueuedChange rpc(String name, Map<String, dynamic> p) => QueuedChange.of(
    action: 'rpc', targetTable: 'rpc:$name', rpcName: name, payload: p,
    names: const {'P1': 'Salt', 'C1': 'Test Customer'});
QueuedChange row(String action, String table, Map<String, dynamic> p) =>
    QueuedChange.of(action: action, targetTable: table, rpcName: null, payload: p,
        names: const {'P1': 'Salt', 'S1': 'Test Supplier'});
String err(String msg, String code) =>
    'PostgrestException(message: $msg, code: $code, details: , hint: null)';

/// title, "Discard this ...?", a part of what Discard says.
final kinds = <(QueuedChange, String, String, String)>[
  (rpc('process_sale', {'p_id': 'SAL-1'}),
    'Bill SAL-1', 'Discard bill SAL-1?', 'This sale will NOT be recorded'),
  (rpc('void_sale', {'p_id': 'SAL-1'}),
    'Cancellation of bill SAL-1', 'Discard this cancellation?', 'is NOT cancelled'),
  (rpc('settle_client_payment', {'p_id': 'x', 'p_amount': 500, 'p_client_id': 'C1'}),
    'Collection of ₹500.00 from Test Customer', 'Discard this collection?',
    'This payment will NOT be recorded'),
  (rpc('edit_client_payment', {'p_payment_id': 'PAY-1', 'p_amount': 40}),
    'Change to payment PAY-1 (to ₹40.00)', 'Discard this change to a payment?',
    'stays in your books as it was'),
  (rpc('delete_client_payment', {'p_payment_id': 'PAY-1'}),
    'Deleting payment PAY-1', 'Discard this deletion?', 'The payment stays in your books'),
  (rpc('process_purchase', {'p_id': 'x', 'p_total_amount': 90, 'p_product_id': 'P1'}),
    'Purchase of ₹90.00 · Salt', 'Discard this purchase?', 'no stock is added'),
  (rpc('adjust_inventory_atomic', {'p_amount': 5, 'p_product_id': 'P1'}),
    'Stock change of +5 · Salt', 'Discard this stock change?', 'this change is not applied'),
  (row('update', 'sales', {'id': 'SAL-1', 'fields': {'paymentStatus': 'PAID', 'paidAmount': 100}}),
    'Marking bill SAL-1 as paid', 'Discard this payment mark?', 'is NOT marked paid'),
  (row('update', 'sales', {'id': 'SAL-1', 'fields': {'amount_received': 200}}),
    'Amount received on bill SAL-1 (₹200.00)', 'Discard this amount received?',
    'its total and what is paid on it do not change'),
  (row('update', 'sales', {'id': 'SAL-1', 'fields': {'notes': 'x'}}),
    'Change to bill SAL-1', 'Discard this change?', 'as it was before this change'),
  (row('update', 'suppliers', {'id': 'S1', 'fields': {'gstin': 'x'}}),
    'GSTIN of Test Supplier', 'Discard this GSTIN?', 'the GSTIN they had before'),
  (row('upsert', 'clients', {'id': 'C1', 'name': 'Test Customer'}),
    'Customer Test Customer', 'Discard this customer?', 'it stays with its old details'),
  (row('upsert', 'suppliers', {'id': 'S1', 'name': 'Test Supplier'}),
    'Supplier Test Supplier', 'Discard this supplier?', 'it is not added to the shop'),
  (row('upsert', 'vehicles', {'id': 'V1', 'name': 'Van'}),
    'Vehicle Van', 'Discard this vehicle?', 'it is not added to the shop'),
  (row('upsert', 'products', {'id': 'P1', 'name': 'Salt'}),
    'Product Salt', 'Discard this product?', 'until it reads the product again'),
  (row('delete', 'products', {'id': 'P1'}),
    'Deleting product Salt', 'Discard this deletion?', 'The product stays in the shop'),
  (row('upsert', 'expenses', {'id': 'E1', 'category': 'Tea', 'amount': 30}),
    'Expense of ₹30.00 · Tea', 'Discard this expense?', 'This expense will NOT be recorded'),
  (row('upsert', 'product_batches', {'id': 'B1', 'product_id': 'P1', 'expiry_date': '2027-05-01'}),
    'Expiry date 2027-05-01 · Salt', 'Discard this expiry date?',
    'The purchase is a separate entry'),
  (row('upsert', 'something_new', {'id': 'Z'}),
    'Change', 'Discard this change?', 'stays as it is'),
];

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  for (final (change, title, ask, says) in kinds) {
    test('$title: name, reason and Discard', () {
      expect(change.title, title);
      expect(change.discardTitle, ask);
      final refused = err('That day is closed.', 'P0001');
      expect(change.discardMessage(refused), contains(says));
      expect(change.refusal(refused).reason, 'That day is closed.');

      final raw = change.refusal(err('null value in column "x" of relation "y"', '23502'));
      expect('${raw.title} ${raw.reason} ${raw.whatToDo}',
          isNot(anyOf(contains('column'), contains('Postgrest'), contains('23502'))));

      // The reply was lost: nothing is claimed about what the server holds.
      final lost = change.discardMessage(SyncService.kUnconfirmed);
      expect(lost, startsWith('The server may already have done this.'));
      expect(change.refusal(SyncService.kUnconfirmed).title, startsWith('May already be'));
    });
  }

  test('the bill or payment is not there: Discard does not say it stays', () {
    final paid = row('update', 'sales', {'id': 'SAL-1', 'fields': {'paymentStatus': 'PAID'}});
    final gone = ZeroRowsException('sales', 'SAL-1').toString();
    expect(paid.refusal(gone).reason, contains('did not find this bill'));
    expect(paid.discardMessage(gone), isNot(contains('stays in your books')));

    // A deletion whose first reply was lost is answered like this on replay.
    final del = rpc('delete_client_payment', {'p_payment_id': 'PAY-1'});
    final done = err('Receipt PAY-1 not found, or already deleted', 'P0001');
    expect(del.refusal(done).reason, contains('may have been deleted'));
    expect(del.discardMessage(done), isNot(contains('stays in your books')));
  });

  test('a paid mark that found no bill: where the money may belong', () {
    const says = 'If the money came, check the bill in the shop it was made in.';
    final gone = ZeroRowsException('sales', 'SAL-1').toString();
    final paid = row('update', 'sales', {'id': 'SAL-1', 'fields': {'paymentStatus': 'PAID'}});
    expect(paid.refusal(gone).whatToDo, contains(says));
    expect(paid.discardMessage(gone), contains(says));
    final other = row('update', 'sales', {'id': 'SAL-1', 'fields': {'notes': 'x'}});
    expect(other.refusal(gone).whatToDo, isNot(contains('money')));
    expect(other.discardMessage(gone), isNot(contains('money')));
  });

  test('after a lost reply, what to look for fits the kind of change', () {
    String todo(QueuedChange c) => c.refusal(SyncService.kUnconfirmed).whatToDo;
    expect(todo(rpc('delete_client_payment', {'p_payment_id': 'PAY-1'})),
        contains('If the payment is gone, tap Discard. If it is still there, tap Retry.'));
    expect(todo(row('delete', 'products', {'id': 'P1'})),
        contains('If the product is gone, tap Discard.'));
    expect(todo(rpc('edit_client_payment', {'p_payment_id': 'PAY-1', 'p_amount': 40})),
        contains('If the payment shows the change, tap Discard.'));
    expect(todo(rpc('adjust_inventory_atomic', {'p_amount': 5, 'p_product_id': 'P1'})),
        contains('If it is there, tap Discard. If it is not, tap Retry.'));
  });

  test('a login with no shop is told so in plain words', () {
    const id = '00000000-0000-0000-0000-0000000000b1';
    final e = err('Tenant Resolution Failed: User $id has no assigned tenant.', 'P0001');
    for (final (c, _, _, _) in kinds) {
      final r = c.refusal(e);
      expect(r.reason, startsWith('This login is not linked to a shop'));
      expect('${r.title} ${r.reason} ${r.whatToDo}',
          isNot(anyOf(contains(id), contains('Tenant'), contains('tenant'))));
    }
  });

  test('a purchase whose own number is taken may be in the books', () {
    final p = rpc('process_purchase', {'p_id': 'x'});
    final e = err('duplicate key value violates unique constraint "purchases_pkey"', '23505');
    expect(p.mayHaveLanded(e), isTrue);
    expect(p.discardMessage(e), startsWith('The server may already have done this.'));
  });

  group('on the screens', () {
    late AppDatabase db;
    late FakeSyncTransport net;
    late SyncService svc;
    setUp(() {
      db = AppDatabase.connect(NativeDatabase.memory());
      net = FakeSyncTransport(online: false);
      svc = SyncService(db, transport: net, autoStart: false);
    });
    tearDown(() => svc.dispose());

    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    // The fake server has no such bill, so the paid mark is refused.
    Future<void> pump(WidgetTester t, Widget home) async {
      await svc.updateOnlineOrQueue(
          'sales', 'SAL-7', {'paymentStatus': 'PAID', 'paidAmount': 100});
      net.online = true;
      await svc.sync();
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncServiceProvider.overrideWithValue(svc),
          tenantContextProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(home: home),
      ));
      await settle(t);
    }

    Future<void> discard(WidgetTester t) async {
      expect(find.text('Marking bill SAL-7 as paid'), findsOneWidget);
      expect(find.textContaining('ZERO_ROWS'), findsNothing);
      await t.tap(find.text('Discard'));
      await settle(t);
      expect(find.text('Discard this payment mark?'), findsOneWidget);
      expect(find.textContaining('will not appear in your books'), findsNothing);
      await t.tap(find.text('Discard').last);
      await settle(t);
      expect((await db.select(db.syncMutations).get()).single.status, JobStatus.discarded);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    }

    testWidgets('a refused paid mark is in the sheet, not "other changes"', (t) async {
      await pump(t, const Scaffold(body: OfflineSalesBanner()));
      await t.tap(find.byKey(const Key('offline-sales-banner')));
      await settle(t);
      expect(find.text('Refused by the server · bill not marked paid'), findsOneWidget);
      expect(find.textContaining('other change'), findsNothing);
      await discard(t);
    });

    // A small phone with the text size at its largest.
    Future<void> small(WidgetTester t, Widget home) async {
      await pump(t, home);
      t.view.physicalSize = const Size(320, 640);
      t.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await settle(t);
    }

    Future<void> end(WidgetTester t) async {
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    }

    testWidgets('large text, small phone: Sync diagnostics shows what to do', (t) async {
      await small(t, const SyncDiagnosticsScreen());
      final note = find.textContaining('nothing left to change, tap Discard.');
      expect(note, findsOneWidget);
      expect(t.renderObject<RenderParagraph>(note).didExceedMaxLines, isFalse);
      await end(t);
    });

    testWidgets('large text, small phone: the sheet fits', (t) async {
      await small(t, const Scaffold(body: OfflineSalesBanner()));
      await t.tap(find.byKey(const Key('offline-sales-banner')));
      await settle(t);
      expect(find.text('Marking bill SAL-7 as paid'), findsOneWidget);
      await end(t);
    });

    testWidgets('and in Sync diagnostics', (t) async {
      await pump(t, const SyncDiagnosticsScreen());
      expect(find.textContaining('UPDATE sales'), findsNothing);
      // Two small buttons beside each other, at the right.
      final d = t.getRect(find.bySemanticsLabel('Discard'));
      final r = t.getRect(find.bySemanticsLabel('Retry'));
      expect(d.top, r.top);
      expect(d.right, lessThan(r.left));
      expect(r.right, 390 - 16 - 14);
      await discard(t);
    });
  });
}
