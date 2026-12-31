// Close Day with bills still waiting on this phone (send_bills_mode), on the
// real screen: the real outbox, sender and reads, with a stand-in server.
// Made-up figures.
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'shop_sync_settings_test.dart' show ctxFor;
import 'support/fake_sync_transport.dart';

final _day = todayIst();

/// The tables the Day Book reads. A bill sent to it is written as process_sale
/// and its triggers do: status and paid from the amount taken, that amount in
/// the cash book, or a client payment when it was paid on a credit bill.
class _Server extends FakeSyncTransport {
  _Server() : super(online: true);

  final tables = <String, List<Map<String, dynamic>>>{
    'day_book': [
      {'id': 'DB', 'tenant_id': 'T1', 'date': _day, 'opening_balance': 1000},
    ],
  };

  /// Every row the phone saved to day_book.
  final saved = <Map<String, dynamic>>[];

  /// Tables whose read fails.
  final down = <String>{};

  /// Runs once a bill was recorded.
  void Function()? afterSale;

  void add(String table, Map<String, dynamic> row) =>
      (tables[table] ??= []).add({'created_at': '${_day}T06:00:00Z', 'date': _day, ...row});

  void bill(String id, num total, num paid, {String method = 'CASH', String? client}) {
    add('sales', {
      'id': id, 'totalAmount': total, 'paidAmount': paid, 'paymentMethod': method, 'shopId': client,
      'paymentStatus': paid >= total ? 'PAID' : paid > 0 ? 'PARTIAL' : 'UNPAID', 'items': [],
    });
    if (paid <= 0) return;
    if (method == 'CREDIT') {
      add('client_payments', {'id': 'CP-$id', 'amount': paid, 'payment_method': 'CASH', 'client_id': client});
    } else {
      add('account_transactions', {'id': 'ATX-$id', 'ref_id': id, 'amount': paid, 'mode': method, 'direction': 'IN'});
    }
  }

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> p) async {
    await super.rpc(name, p);
    if (name != 'process_sale') return null;
    final total = p['p_total_amount'] as num;
    final paid = (p['p_paid_amount'] as num?) ?? (p['p_payment_status'] == 'PAID' ? total : 0);
    bill(p['p_id'] as String, total, paid > total ? total : paid,
        method: p['p_payment_method'] as String, client: p['p_shop_id'] as String?);
    afterSale?.call();
    return null;
  }

  Future<http.Response> answer(http.Request r) async {
    http.Response json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status,
        request: r, headers: {'content-type': 'application/json'});
    final table = r.url.pathSegments.last;
    if (down.contains(table)) return json({'message': 'down', 'code': 'XX000'}, 400);
    if (r.method == 'POST') {
      saved.add(Map<String, dynamic>.from(jsonDecode(r.body) as Map));
      return json([], 201);
    }
    return json(tables[table] ?? []);
  }
}

/// The real outbox, without drift's watched queries (they need real time).
class _Outbox extends SyncService {
  _Outbox(super.db, {super.transport}) : super(autoStart: false);
  @override
  Stream<int> watchFailedCount() => Stream.value(0);
  @override
  Stream<int> watchPendingCount() => Stream.value(0);
  @override
  Stream<int> watchWaitingBillCount() => Stream.value(0);
  @override
  Stream<int> watchUnsyncedSaleCount() => Stream.value(0);
}

void main() {
  late _Server server;
  late AppDatabase db;
  late _Outbox outbox;
  late SupabaseClient client;

  setUp(() {
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    server = _Server();
    db = AppDatabase.connect(NativeDatabase.memory());
    outbox = _Outbox(db, transport: server)..sendBillsMode = SendBillsMode.endOfDay;
    client = SupabaseClient('http://standin.localhost', 'standin-key',
        httpClient: MockClient(server.answer));
  });
  tearDown(() => client.dispose());

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Map<String, dynamic> bill(String id, double total, double? paid, {String method = 'CASH', String? client}) => {
        ...saleParams(id, total: total, method: method),
        'p_date': _day,
        'p_shop_id': client,
        'p_paid_amount': ?paid,
      };

  Future<void> open(WidgetTester t, List<Map<String, dynamic>> waiting) async {
    t.view.physicalSize = const Size(1200, 6000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    for (final b in waiting) {
      await outbox.sendSale(b);
    }
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => ctxFor(['OWNER'])),
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(outbox),
        billSenderProvider.overrideWith((ref) => BillSender(outbox)),
        daybookRepositoryProvider.overrideWithValue(DaybookRepository(client, db)),
      ],
      child: const MaterialApp(home: DayBookScreen()),
    ));
    await settle(t);
  }

  Future<void> slide(WidgetTester t) async {
    t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
    await settle(t);
  }

  Future<void> press(WidgetTester t, Finder f) async {
    await t.tap(f);
    await settle(t);
  }

  Finder amount(String s) => find.textContaining(s);
  final sendNow = find.byKey(const Key('bills-send-now'));
  final lock = find.text('Lock day');

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    outbox.dispose();
    await t.pump(const Duration(seconds: 10));
  }

  void check(String name, Future<void> Function(WidgetTester) body) => testWidgets(name, (t) async {
        try {
          await body(t);
        } finally {
          await done(t);
        }
      });

  check('a cash bill of 500 with 300 taken, waiting: the drawer has 300 of it', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    expect(amount('1,300'), findsWidgets);
    expect(amount('1,500'), findsNothing);
  });

  check('Close Day sends it, and saves what was taken', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    await slide(t);
    await press(t, sendNow);
    expect(server.recorded.keys, ['SAL-1']);
    await press(t, lock);
    expect(server.saved, hasLength(1));
    expect(server.saved.single, containsPair('closing_balance', 1300));
    expect(server.saved.single, containsPair('total_sales', 300));
    expect(server.saved.single, containsPair('is_closed', true));
  });

  check('what came in meanwhile is in the dialog and in what is saved', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    server.afterSale = () => server.bill('SAL-OTHER', 200, 200); // another device
    await slide(t);
    await press(t, sendNow);
    expect(
        find.descendant(of: find.ancestor(of: lock, matching: find.byType(Column)).first, matching: amount('1,500')),
        findsOneWidget);
    expect(server.saved, isEmpty, reason: 'shown before it is saved');
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1500));
    expect(server.saved.single, containsPair('total_sales', 500));
  });

  check('no bill waiting: the day is read again all the same', (t) async {
    await open(t, []);
    server.bill('SAL-OTHER', 200, 200);
    await slide(t);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1200));
  });

  check('the bill cannot be sent: it says so, nothing is saved', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    server.online = false;
    await slide(t);
    await press(t, sendNow);
    expect(find.byKey(const Key('bills-not-sent')), findsOneWidget);
    expect(lock, findsNothing);
    expect(server.saved, isEmpty);
  });

  for (final table in ['sales', 'account_transactions', 'client_refunds', 'day_book']) {
    check('sent, but $table cannot be read again: it says so, nothing is saved', (t) async {
      await open(t, [bill('SAL-1', 500, 300)]);
      server.afterSale = () => server.down.add(table);
      await slide(t);
      await press(t, sendNow);
      expect(server.recorded.keys, ['SAL-1']);
      expect(find.byKey(const Key('day-not-read-again')), findsOneWidget);
      expect(lock, findsNothing);
      expect(server.saved, isEmpty);
    });
  }

  check('closed on another device meanwhile: it says so, nothing is saved', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    server.afterSale = () => server.tables['day_book']!.single['is_closed'] = true;
    await slide(t);
    await press(t, sendNow);
    expect(find.textContaining('already closed'), findsOneWidget);
    expect(lock, findsNothing);
    expect(server.saved, isEmpty);
  });

  check('the opening changed while the dialog was open: not saved', (t) async {
    await open(t, []);
    await slide(t);
    server.tables['day_book']!.single['opening_balance'] = 900;
    await press(t, lock);
    expect(find.textContaining('opening cash of this day was changed'), findsOneWidget);
    expect(server.saved, isEmpty);
  });

  check('money taken on a waiting credit bill of a client: the same before and after', (t) async {
    await open(t, [bill('SAL-2', 500, 200, method: 'CREDIT', client: 'C1')]);
    expect(amount('1,200'), findsWidgets);
    await slide(t);
    await press(t, sendNow);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1200));
    expect(server.saved.single, containsPair('total_sales', 500));
  });

  check('a waiting UPI bill not paid yet, and a bill paid in full', (t) async {
    await open(t, [
      bill('SAL-3', 700, null, method: 'UPI')..['p_payment_status'] = 'PENDING',
      bill('SAL-4', 400, null),
      bill('SAL-5', 50, 100), // change was given back
    ]);
    expect(amount('1,450'), findsWidgets);
    expect(find.textContaining('+ ₹700'), findsNothing);
  });
}
