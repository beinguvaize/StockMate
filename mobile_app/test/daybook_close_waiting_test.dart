// Close Day with bills still waiting on this phone (send_bills_mode), on the
// real screen: the real outbox, sender and reads, with a stand-in server.
// Made-up figures.
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase, SyncMutationsCompanion;
import 'package:mobile_app/core/database/mirror_tables.dart' show dayBookFromServer;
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
import 'support/asked_for.dart';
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

  /// Every row save_day_book wrote, and the ids and differences of its requests.
  final saved = <Map<String, dynamic>>[];
  final opIds = <String>[];
  final posted = <num>[];

  /// The answer to the next save is lost: after it was written, or before.
  bool loseAnswer = false, loseRequest = false;

  /// Runs once, before a save is looked at.
  void Function()? beforeSave;

  /// Tables whose read fails.
  final down = <String>{};

  /// The answer of day_book_late_cash, [lateAfter] the asking; null for an older server.
  num? late;
  Duration lateAfter = Duration.zero;

  /// A close is refused as one that lost to another device is.
  bool refuseClose = false;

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
      add('account_transactions', {'id': 'ATX-$id', 'ref_id': id, 'amount': paid, 'mode': method, 'direction': 'IN', 'ref_type': 'SALE'});
    }
  }

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> p) async {
    await super.rpc(name, p);
    if (name == 'settle_client_payment') {
      add('client_payments', {'id': p['p_id'], 'amount': p['p_amount'], 'payment_method': p['p_method'], 'client_id': p['p_client_id']});
    }
    if (name == 'process_purchase') {
      final total = p['p_total_amount'] as num, credit = p['p_payment_type'] == 'CREDIT';
      add('purchases', {'id': p['p_id'], 'total_amount': total, 'payment_type': p['p_payment_type']});
      final paid = (p['p_paid_amount'] as num?) ?? (credit ? 0 : total); // post_purchase_to_ledger
      if (paid > 0) {
        add('account_transactions', {
          'id': 'ATX-${p['p_id']}', 'ref_id': p['p_id'], 'amount': paid, 'mode': credit ? 'CASH' : p['p_payment_type'], 'direction': 'OUT', 'ref_type': 'PURCHASE',
        });
      }
    }
    if (name != 'process_sale') return null;
    final total = p['p_total_amount'] as num;
    final paid = (p['p_paid_amount'] as num?) ?? (p['p_payment_status'] == 'PAID' ? total : 0);
    bill(p['p_id'] as String, total, paid > total ? total : paid,
        method: p['p_payment_method'] as String, client: p['p_shop_id'] as String?);
    afterSale?.call();
    return null;
  }

  Map<String, dynamic> get day =>
      tables['day_book']!.firstWhere((r) => r['date'] == _day && r['location_id'] == null);

  /// day_book_stamp: the day's opening, its count and its money rows.
  String stamp() => jsonEncode([
        for (final r in tables['day_book']!)
          if (r['date'] == _day && r['location_id'] == null) [r['opening_balance'], r['physical_cash']],
        for (final t in tables.keys)
          if (t != 'day_book') tables[t],
      ]);

  /// save_day_book's rule (20270269); the hint when it refuses.
  String? save(Map<String, dynamic> p) {
    expectSync([p['p_tenant_id'], p['p_date'], p['p_location_id']], ['T1', _day, allStoresLocationId]);
    if (opIds.contains(p['p_op_id'])) return null;
    if (refuseClose || day['is_closed'] == true) return 'DAY_CLOSED';
    final close = p['p_action'] == 'CLOSE';
    if (close && p['p_opening'] != day['opening_balance']) return 'OPENING_CHANGED';
    if (close && p['p_seen'] != stamp()) return 'DAY_CHANGED';
    opIds.add(p['p_op_id'] as String);
    if (p['p_action'] != 'COUNT') day['opening_balance'] = p['p_opening'];
    if (p['p_action'] != 'OPENING') {
      day['physical_cash'] = p['p_physical'] ?? (p['p_count_cleared'] == true ? null : day['physical_cash']);
    }
    if (close) {
      day.addAll({'closing_balance': p['p_closing'], 'total_sales': p['p_total_sales'], 'is_closed': true});
      final counted = day['physical_cash'] as num?;
      if (counted != null && counted != p['p_closing']) posted.add(counted - (p['p_closing'] as num));
    }
    saved.add({...day});
    return null;
  }

  Future<http.Response> answer(http.Request r) async {
    http.Response json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status,
        request: r, headers: {'content-type': 'application/json'});
    final table = r.url.pathSegments.last;
    if (down.contains(table)) return json({'message': 'down', 'code': 'XX000'}, 400);
    if (table == 'day_book_stamp') return json(stamp());
    if (table == 'day_book_late_cash') {
      if (lateAfter > Duration.zero) await Future<void>.delayed(lateAfter);
      return late == null ? json({'message': 'no such function', 'code': 'PGRST202'}, 404) : json(late!);
    }
    if (r.method == 'POST') {
      if (table != 'save_day_book') throw StateError('only save_day_book may write the day, not $table');
      if (loseRequest) {
        loseRequest = false;
        throw http.ClientException('Connection reset by peer');
      }
      beforeSave?.call();
      beforeSave = null;
      final hint = save(Map<String, dynamic>.from(jsonDecode(r.body) as Map));
      if (loseAnswer) {
        loseAnswer = false;
        throw http.ClientException('Connection closed before full header was received');
      }
      return hint == null ? json({}) : json({'message': 'refused', 'code': 'P0001', 'hint': hint}, 400);
    }
    return json(askedFor(r, [
      for (final row in tables[table] ?? const <Map<String, dynamic>>[])
        if (table == 'day_book') {...row, 'location_id': row['location_id'] ?? allStoresLocationId} else row
    ]));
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

  final changed = find.textContaining('The figures changed while you were closing');

  check('the opening changed while the dialog was open: the new figure is shown, then saved', (t) async {
    await open(t, []);
    await slide(t);
    expect(changed, findsNothing);
    server.tables['day_book']!.single['opening_balance'] = 900;
    await press(t, lock);
    expect(changed, findsOneWidget);
    expect(server.saved, isEmpty);
    await press(t, lock);
    expect(server.saved.single, containsPair('opening_balance', 900));
    expect(server.saved.single, containsPair('closing_balance', 900));
  });

  check('a bill lands while the dialog is open: nothing saved until the new figures were confirmed', (t) async {
    await open(t, []);
    await slide(t);
    server.bill('SAL-OTHER', 200, 200);
    await press(t, lock);
    expect(server.saved, isEmpty);
    expect(changed, findsOneWidget);
    expect(find.descendant(of: find.ancestor(of: lock, matching: find.byType(Column)).first, matching: amount('1,200')),
        findsOneWidget);
    await press(t, find.text('Cancel'));
    expect(server.saved, isEmpty);
    await slide(t);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1200));
  });

  check('the read on Lock day fails: nothing is saved', (t) async {
    await open(t, []);
    await slide(t);
    server.down.add('sales');
    await press(t, lock);
    expect(find.byKey(const Key('day-not-read-again')), findsOneWidget);
    expect(server.saved, isEmpty);
  });

  check('closed on another device in the same instant: said in words', (t) async {
    await open(t, []);
    await slide(t);
    server.refuseClose = true;
    await press(t, lock);
    expect(find.textContaining('already closed on another device'), findsOneWidget);
    expect(find.textContaining('May not have saved'), findsNothing);
  });

  group('the answer to a close is lost', () {
    Future<void> closeLosing(WidgetTester t, {required bool saved}) async {
      server.day['physical_cash'] = 990;
      await open(t, []);
      await slide(t);
      saved ? server.loseAnswer = true : server.loseRequest = true;
      await press(t, lock);
      expect(find.textContaining('Could not confirm it was saved. Press it again to check: it is saved only once.'), findsOneWidget);
      await t.pump(const Duration(seconds: 10));
      await settle(t);
    }

    check('it was saved: closing again says so, and the difference is posted once', (t) async {
      await closeLosing(t, saved: true);
      await slide(t);
      expect(lock, findsNothing);
      expect(find.text('This day is closed. Your first try was saved.'), findsOneWidget);
      expect(find.byType(BlSlide), findsNothing);
      expect(server.posted, [-10]);
    });

    check('it was saved, and there is still no internet: it does not say the day is open', (t) async {
      await closeLosing(t, saved: true);
      server.down.add('day_book');
      await slide(t);
      expect(find.textContaining('Could not confirm that the day was closed. Check your internet'), findsOneWidget);
      expect(find.textContaining('was not closed'), findsNothing);
    });

    check('it was not saved: closing again closes it, posted once', (t) async {
      await closeLosing(t, saved: false);
      expect(server.saved, isEmpty);
      await slide(t);
      await press(t, lock);
      expect(server.saved, hasLength(1));
      expect(server.posted, [-10]);
    });

    check('it was not saved, and another device closed the day: said so, nothing posted', (t) async {
      await closeLosing(t, saved: false);
      server.day['is_closed'] = true;
      await slide(t);
      expect(find.text('This day is already closed. Nothing was changed.'), findsOneWidget);
      expect([server.saved, server.posted], [isEmpty, isEmpty]);
    });
  });

  check('Close pressed twice at once: one dialog, one close', (t) async {
    server.day['physical_cash'] = 990;
    await open(t, []);
    final close = t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed;
    close();
    close();
    await settle(t);
    expect(lock, findsOneWidget);
    await press(t, lock);
    expect(lock, findsNothing);
    expect(server.saved, hasLength(1));
    expect(server.posted, [-10]);
  });

  check('a count saved on another device while the dialog is open: shown first, then that one is closed', (t) async {
    server.day['physical_cash'] = 990;
    await open(t, []);
    await slide(t);
    server.day['physical_cash'] = 980; // the web, or an older phone app
    await press(t, lock);
    expect(server.saved, isEmpty);
    expect(changed, findsOneWidget);
    expect(find.text('short ₹20'), findsOneWidget);
    await press(t, lock);
    expect(server.posted, [-20]);
  });

  check('an entry lands between the last read and the close: refused in words, the next press closes', (t) async {
    await open(t, []);
    await slide(t);
    server.beforeSave = () => server.bill('SAL-OTHER', 200, 200);
    await press(t, lock);
    expect(find.textContaining('was saved while you were closing, so the day was not closed'), findsOneWidget);
    expect(server.saved, isEmpty);
    await slide(t);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1200));
  });

  check('another day is opened while the day is read again: no dialog, nothing closed', (t) async {
    await open(t, []);
    t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
    ProviderScope.containerOf(t.element(find.byType(DayBookScreen)))
        .read(selectedDayBookDateProvider.notifier).state = '2020-01-02';
    await settle(t);
    expect(lock, findsNothing);
    expect(server.saved, isEmpty);
  });

  for (final (what, counted, amount, words) in [
    ('counted short', 980, '₹980', 'Use the last count'),
    ('counted and balanced', 1000, '₹1,000', 'Use the last count'),
    ('not counted', null, '₹1,000', 'Use the last closing'),
  ]) {
    check('the opening offered after a day $what: $words, $amount', (t) async {
      server.tables['day_book'] = [
        {'id': 'Y', 'tenant_id': 'T1', 'date': '2020-01-02', 'opening_balance': 0, 'closing_balance': 1000, 'physical_cash': counted, 'is_closed': true},
      ];
      await open(t, []);
      expect(find.text(words), findsOneWidget);
      expect(find.text(amount), findsOneWidget);
    });
  }

  group('money sent at once but not delivered', () {
    setUp(() => outbox.sendBillsMode = SendBillsMode.atOnce);
    final owed = <String, (Future<void> Function(), num, String)>{
      'a bill': (() => outbox.sendSale(bill('SAL-1', 500, 300)), 1300, '1 bill'),
      'a collection': (() => outbox.rpcOnlineOrQueue('settle_client_payment', {
            'p_id': 'CP-1', 'p_tenant_id': 'T1', 'p_client_id': 'C1', 'p_amount': 250, 'p_method': 'CASH', 'p_date': _day,
          }), 1250, '1 collection'),
      'a cash purchase': (() => outbox.rpcOnlineOrQueue('process_purchase', {
            'p_id': 'PUR-1', 'p_tenant_id': 'T1', 'p_total_amount': 400, 'p_payment_type': 'CASH', 'p_date': _day,
          }), 600, '1 purchase'),
    };
    for (final MapEntry(key: what, value: (queue, closing, words)) in owed.entries) {
      check('$what: still not delivered, the day stays open and it says what', (t) async {
        server.online = false;
        await queue();
        await open(t, []);
        await slide(t);
        expect(find.textContaining('Not on the server yet: $words.'), findsOneWidget);
        expect(lock, findsNothing);
        expect(server.saved, isEmpty);
      });
      check('$what: delivered by the close, and in what is saved', (t) async {
        server.online = false;
        await queue();
        await open(t, []);
        server.online = true;
        await slide(t);
        await press(t, lock);
        expect(server.saved.single, containsPair('closing_balance', closing));
        expect(await outbox.pendingCount(), 0);
      });
      check('$what: made while the dialog is open and not delivered: not closed', (t) async {
        await open(t, []);
        await slide(t);
        server.online = false;
        await queue();
        await press(t, lock);
        expect(find.textContaining('Not on the server yet: $words.'), findsOneWidget);
        expect(server.saved, isEmpty);
      });
    }

    check('a client or a change to a refused bill does not hold the day open', (t) async {
      server.refuse['SAL-1'] = 'Not enough stock';
      await outbox.queueMutation(targetTable: 'rpc:process_sale', action: 'rpc', rpcName: 'process_sale', payload: bill('SAL-1', 500, 300));
      await outbox.sync(force: true);
      await outbox.updateOnlineOrQueue('sales', 'SAL-1', {'amount_received': 300});
      server.online = false;
      await outbox.upsertOnlineOrQueue('clients', {'id': 'C1', 'tenant_id': 'T1', 'name': 'Buyer'});
      expect(await outbox.pendingCount(), 2);
      await open(t, []);
      await slide(t);
      await press(t, lock);
      expect(server.saved.single, containsPair('closing_balance', 1000));
    });
  });

  // What to do about a refused entry with cash in it.
  String path(String count, {String it = 'it'}) =>
      'Retry or discard $it before you close. If you close now, $count; the next day, discard $it and enter $it again.';

  check('the server refuses a bill during the sending: the dialog says its cash may be in the drawer', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    server.refuse['SAL-1'] = 'Not enough stock';
    await slide(t);
    await press(t, sendNow);
    expect(find.textContaining('The server refused 1 bill of ₹500'), findsOneWidget);
    expect(find.textContaining('its cash may be in the drawer. ${path('do not count the ₹300 taken in cash')}'), findsOneWidget);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1000));
  });

  group('refused by the server, the dialog names it', () {
    Map<String, dynamic> collection(String id, num amount, {String? date, String shop = 'T1'}) =>
        {'p_id': id, 'p_tenant_id': shop, 'p_client_id': 'C1', 'p_amount': amount, 'p_method': 'CASH', 'p_date': date ?? _day};
    final purchase = {'p_id': 'PUR-1', 'p_tenant_id': 'T1', 'p_total_amount': 400, 'p_payment_type': 'CASH', 'p_date': _day};
    final supplier = {'p_id': 'SP-1', 'p_tenant_id': 'T1', 'p_amount': 150, 'p_date': _day};
    final expense = {'id': 'EXP-1', 'tenant_id': 'T1', 'amount': 90, 'date': _day};

    Future<void> refused(String kind, Map<String, dynamic> payload) => db.into(db.syncMutations).insert(
        SyncMutationsCompanion.insert(
            targetTable: kind == 'expenses' ? kind : 'rpc:$kind',
            action: kind == 'expenses' ? 'upsert' : 'rpc',
            rpcName: kind == 'expenses' ? const Value.absent() : Value(kind),
            payload: jsonEncode(payload),
            status: const Value(JobStatus.failed)));

    final one = <(String, Map<String, dynamic>, String, String)>[
      ('settle_client_payment', collection('CP-1', 250), '1 collection of ₹250. It is not in these figures, but its cash may be in the drawer.', 'do not count the ₹250 taken in cash'),
      ('process_purchase', purchase, '1 purchase of ₹400. It is not in these figures, but its cash may have left the drawer.', 'count the ₹400 paid in cash as if it were still there'),
      ('settle_purchase_payment', supplier, '1 supplier payment of ₹150. It is not in these figures, but its cash may have left the drawer.', 'count the ₹150 paid in cash as if it were still there'),
      ('expenses', expense, '1 expense of ₹90. It is not in these figures, but its cash may have left the drawer.', 'count the ₹90 paid in cash as if it were still there'),
    ];
    for (final (kind, payload, words, count) in one) {
      check(kind, (t) async {
        await refused(kind, payload);
        await open(t, []);
        await slide(t);
        expect(find.text('The server refused $words ${path(count)}'), findsOneWidget);
        await press(t, lock);
        expect(server.saved.single, containsPair('closing_balance', 1000));
      });
    }

    check('several kinds: each with its count and total', (t) async {
      await refused('expenses', expense);
      await refused('settle_client_payment', collection('CP-1', 250));
      await refused('settle_client_payment', collection('CP-2', 100));
      await refused('process_sale', bill('SAL-1', 500, 300));
      await open(t, []);
      await slide(t);
      expect(
          find.text('The server refused 1 bill of ₹500, 2 collections of ₹350 in all and 1 expense of ₹90. '
              'They are not in these figures, but their cash may have moved. '
              '${path('do not count the ₹650 taken in cash and count the ₹90 paid in cash as if it were still there', it: 'them')}'),
          findsOneWidget);
    });

    // Cash taken is not counted and cash paid out is; without cash nothing is said of it.
    const none = 'It is not in these figures.';
    String taken(String v) => 'its cash may be in the drawer. ${path('do not count the $v taken in cash')}';
    String paid(String v) => 'its cash may have left the drawer. ${path('count the $v paid in cash as if it were still there')}';
    final cash = <String, (String, Map<String, dynamic>, String)>{
      'a cash bill paid in full': ('process_sale', bill('SAL-1', 500, null), taken('₹500')),
      'more handed over than the bill': ('process_sale', bill('SAL-1', 500, 900), taken('₹500')),
      'an amount with paise': ('process_sale', bill('SAL-1', 500, 300.5), taken('₹300.50')),
      "a client's credit bill, part paid at the counter": ('process_sale', bill('SAL-1', 500, 200, method: 'CREDIT', client: 'C1'), taken('₹200')),
      // The server posts no cash of it, sent or not.
      'a credit bill of no client, part paid at the counter': ('process_sale', bill('SAL-1', 500, 200, method: 'CREDIT'), none),
      'a credit bill with nothing taken': ('process_sale', bill('SAL-1', 500, 0, method: 'CREDIT', client: 'C1'), none),
      'a UPI bill': ('process_sale', bill('SAL-1', 500, 500, method: 'UPI'), none),
      'a cash bill with nothing taken': ('process_sale', bill('SAL-1', 500, 0), none),
      'a UPI collection': ('settle_client_payment', collection('CP-1', 250)..['p_method'] = 'UPI', none),
      'a cash purchase': ('process_purchase', purchase, paid('₹400')),
      'a purchase on credit': ('process_purchase', {...purchase, 'p_payment_type': 'CREDIT'}, none),
      'a purchase on credit, 40 of it paid now': ('process_purchase', {...purchase, 'p_payment_type': 'CREDIT', 'p_paid_amount': 40}, paid('₹40')),
      'a supplier payment': ('settle_purchase_payment', supplier, paid('₹150')),
      'a supplier payment by bank': ('settle_purchase_payment', {...supplier, 'p_method': 'BANK'}, none),
      'an expense': ('expenses', expense, paid('₹90')),
      'a UPI expense': ('expenses', {...expense, 'payment_method': 'UPI'}, none),
    };
    for (final MapEntry(key: what, value: (kind, payload, words)) in cash.entries) {
      check('$what: $words', (t) async {
        await refused(kind, payload);
        await open(t, []);
        await slide(t);
        expect(t.widget<Text>(find.textContaining('The server refused')).data, endsWith(words));
      });
    }

    check('a small phone with the largest text: the line is whole and Lock day can be reached', (t) async {
      await refused('expenses', expense);
      await refused('settle_client_payment', collection('CP-1', 1234567));
      await refused('process_sale', bill('SAL-1', 9876543, null));
      await open(t, []);
      t.view.physicalSize = const Size(360 * 3, 640 * 3);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pump();
      await slide(t);
      final line = find.textContaining('do not count the ₹1,11,11,110 taken in cash and count the ₹90 paid');
      expect(line, findsOneWidget);
      expect(t.getRect(line).left, greaterThanOrEqualTo(0));
      expect(t.getRect(line).right, lessThanOrEqualTo(360));
      // The figure rows are too narrow for the test font, wider than the app's.
      t.takeException();
      await t.ensureVisible(lock);
      await settle(t);
      await press(t, lock);
      expect(server.saved, hasLength(1));
    });

    check('of a closed day or another shop: not named', (t) async {
      server.tables['day_book']!.add({'id': 'D0', 'tenant_id': 'T1', 'date': '2020-01-01', 'closing_balance': 700, 'is_closed': true});
      await refused('settle_client_payment', collection('CP-1', 250, date: '2020-01-01'));
      await refused('settle_client_payment', collection('CP-2', 250, shop: 'T2'));
      await open(t, []);
      await slide(t);
      expect(lock, findsOneWidget);
      expect(find.textContaining('refused'), findsNothing);
    });
  });

  // The way out depends on whether the opening saved for the day has the cash.
  for (final (what, opening, words) in [
    ('the opening is the cash carried, so without it', 700,
        " Its cash is not in this day's opening. Discard it and enter it again today; do not retry it. "
            'If you close now, do not count the ₹500 taken in cash; the next day, discard it and enter it again.'),
    ('the opening is that and its cash', 1200,
        " This day's opening has its cash already: retry it before you close, save the opening again, and count the drawer as it is."),
    ('any other opening', 900,
        " If this day's opening was counted with its cash, retry it before you close, save the opening again, and count the drawer as it is. "
            'If it was not, discard it and enter it again today, before you close.'),
  ]) {
    check('refused on a day before that nobody closed, $what', (t) async {
      server.tables['day_book'] = [
        {'id': 'DB', 'tenant_id': 'T1', 'date': _day, 'opening_balance': opening},
        {'id': 'D0', 'tenant_id': 'T1', 'date': '2020-01-01', 'closing_balance': 700, 'is_closed': true},
      ];
      Future<void> refused(Map<String, dynamic> p) => db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
          targetTable: 'rpc:process_sale', action: 'rpc', rpcName: const Value('process_sale'),
          payload: jsonEncode(p), status: const Value(JobStatus.failed)));
      await refused(bill('SAL-1', 500, null)..['p_date'] = '2020-01-03');
      await open(t, []);
      await slide(t);
      expect(find.text('The server refused 1 bill of ₹500 (3 Jan), of a day nobody closed.$words'), findsOneWidget);
      await press(t, lock);
      expect(server.saved.single, containsPair('closing_balance', opening));
    });
  }

  check('a purchase of a day before cannot be sent: no opening is offered, and it says why', (t) async {
    server.tables['day_book'] = [
      {'id': 'D0', 'tenant_id': 'T1', 'date': '2020-01-01', 'location_id': allStoresLocationId, 'closing_balance': 700, 'is_closed': true},
    ];
    await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
        targetTable: 'rpc:process_purchase', action: 'rpc', rpcName: const Value('process_purchase'),
        payload: jsonEncode({'p_id': 'P1', 'p_tenant_id': 'T1', 'p_total_amount': 100, 'p_payment_type': 'CASH', 'p_date': '2020-01-03'})));
    server.online = false;
    await open(t, []);
    expect(find.textContaining('not on the server yet: 1 purchase.'), findsOneWidget);
    expect(find.text('Use the last closing'), findsNothing);
    server.online = true;
    await press(t, find.text('Try again'));
    expect(find.text('Use the last closing'), findsOneWidget);
  });

  check('a held bill of a day before with a change: Send now, which helps, is offered', (t) async {
    server.tables['day_book'] = [
      {'id': 'D0', 'tenant_id': 'T1', 'date': '2020-01-01', 'location_id': allStoresLocationId, 'closing_balance': 700, 'is_closed': true},
    ];
    await outbox.sendSale(bill('SAL-1', 500, 500)..['p_date'] = '2020-01-03');
    await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
        targetTable: 'sales', action: 'update', payload: jsonEncode({'id': 'SAL-1', 'tenant_id': 'T1', 'notes': 'x'})));
    await open(t, []);
    expect(find.textContaining('not on the server yet: 1 bill change. This phone keeps bills until you send them'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    await press(t, find.text('Send now'));
    expect(server.recorded.keys, ['SAL-1']);
    expect(find.textContaining('not on the server yet'), findsNothing);
    expect(find.text('Use the last closing'), findsOneWidget); // the stand-in server dates the bill today
  });

  check('Send now without internet: it says that it did not go', (t) async {
    server.tables['day_book'] = [
      {'id': 'D0', 'tenant_id': 'T1', 'date': '2020-01-01', 'location_id': allStoresLocationId, 'closing_balance': 700, 'is_closed': true},
    ];
    await outbox.sendSale(bill('SAL-1', 500, 500)..['p_date'] = '2020-01-03');
    await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
        targetTable: 'sales', action: 'update', payload: jsonEncode({'id': 'SAL-1', 'tenant_id': 'T1', 'notes': 'x'})));
    await open(t, []);
    server.online = false;
    await press(t, find.text('Send now'));
    expect(find.text('Some bills could not be sent. Check the internet and try again.'), findsOneWidget);
    expect(find.text('Send now'), findsOneWidget);
  });

  check('late cash unread at the close: refused, nothing posted; read, the close has it', (t) async {
    server.late = 200;
    server.day['physical_cash'] = 1200; // the drawer has it
    await open(t, []);
    expect(find.text('Arrived after the close'), findsOneWidget);
    server.down.add('day_book_late_cash');
    await slide(t);
    expect(lock, findsNothing);
    expect(find.text('The cash that arrived after the close could not be read, so the day was not closed. '
        'Check your internet and press Try again.'), findsOneWidget);
    expect(find.textContaining('This day cannot be closed until'), findsOneWidget);
    for (final e in find.ancestor(of: find.text('Try again'), matching: find.byType(BlTap)).evaluate()) {
      expect(e.size!.height, greaterThanOrEqualTo(48));
      expect(e.size!.width, greaterThanOrEqualTo(48));
    }
    expect([server.saved, server.posted], [isEmpty, isEmpty]);
    server.down.clear();
    await t.pump(const Duration(seconds: 10)); // the message goes
    await settle(t);
    await press(t, find.text('Try again').last);
    await slide(t);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1200));
    expect(server.posted, isEmpty);
  });

  group('a closed day: the difference that was saved', () {
    void closed(Map<String, dynamic> row) => server.day.addAll({
          'opening_balance': 11079.5, 'closing_balance': 11079.5, 'physical_cash': 12000, 'variance': 920.5, 'cash_book_total': 5000, 'is_closed': true, ...row,
        });

    check('a bill of the day arrives after the close: the same difference, and the closing then', (t) async {
      closed({});
      server.bill('SAL-LATE', 129.8, 129.8);
      await open(t, []);
      expect(find.text('₹11,209.30'), findsWidgets); // the book now
      expect(find.text('Cash over · + ₹920.50'), findsOneWidget);
      expect(find.text('saved'), findsOneWidget);
      expect(amount('790.70'), findsNothing);
      expect(find.text('Book balance was ₹11,079.50 when this day was closed'), findsOneWidget);
    });

    check('nothing came since: no second closing', (t) async {
      closed({});
      await open(t, []);
      expect(find.text('Cash over · + ₹920.50'), findsOneWidget);
      expect(amount('when this day was closed'), findsNothing);
    });

    check('balanced then: still balanced', (t) async {
      closed({'physical_cash': 11079.5, 'variance': 0});
      server.bill('SAL-LATE', 129.8, 129.8);
      await open(t, []);
      expect(find.text('Balanced · no difference'), findsOneWidget);
      expect(amount('Book balance was ₹11,079.50'), findsOneWidget);
    });

    check('a count and no saved difference: against the closing then', (t) async {
      closed({'variance': null});
      server.bill('SAL-LATE', 129.8, 129.8);
      await open(t, []);
      expect(find.text('Cash over · + ₹920.50'), findsOneWidget);
    });

    check('closed before 20270316: the count against the book now, not called saved; History the same', (t) async {
      closed({'cash_book_total': null});
      server.bill('SAL-LATE', 129.8, 129.8);
      await open(t, []);
      expect(find.text('Cash over · + ₹790.70'), findsOneWidget);
      expect(find.text('saved'), findsNothing);
      expect(amount('Book balance was ₹11,079.50'), findsOneWidget);
      await press(t, find.bySemanticsLabel('Day Book history'));
      expect(find.text('Over ₹790.70'), findsOneWidget);
      expect(find.text('₹11,209.30'), findsOneWidget);
    });

    check('closed without a count: nothing to compare', (t) async {
      closed({'physical_cash': null, 'variance': null});
      server.bill('SAL-LATE', 129.8, 129.8);
      await open(t, []);
      expect(find.text('No cash count was saved for this day.'), findsOneWidget);
      expect(amount('when this day was closed'), findsNothing);
    });

    check('History has the same saved figures, to the paisa', (t) async {
      closed({});
      server.bill('SAL-LATE', 129.8, 129.8);
      await open(t, []);
      await press(t, find.bySemanticsLabel('Day Book history'));
      expect(find.text('Over ₹920.50'), findsOneWidget);
      expect(find.text('₹11,079.50'), findsOneWidget);
    });
  });

  check('a slow answer about late cash is waited for, never closed without', (t) async {
    server.late = 200;
    server.day['physical_cash'] = 1200;
    await open(t, []);
    server.lateAfter = const Duration(seconds: 12);
    await slide(t);
    expect(lock, findsNothing);
    await t.pump(const Duration(seconds: 12));
    await settle(t);
    server.lateAfter = Duration.zero;
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 1200));
    expect(server.posted, isEmpty);
  });

  check('while the day is read again after a save, a count waits', (t) async {
    await open(t, []);
    server.lateAfter = const Duration(seconds: 12);
    ProviderScope.containerOf(t.element(find.byType(DayBookScreen))).invalidate(dayLedgerProvider(_day));
    await t.pump();
    await t.enterText(find.byType(TextField).last, '990');
    await t.pump();
    expect(find.text('Save count'), findsNothing);
    expect(find.text('Reading the day…'), findsOneWidget);
    await t.pump(const Duration(seconds: 12));
    await settle(t);
    expect(find.text('Save count'), findsOneWidget);
  });

  check('no answer about late cash in 15 seconds: the day is shown, and says that it is missing', (t) async {
    server.late = 200;
    server.lateAfter = const Duration(seconds: 90);
    await open(t, []);
    const missing = 'Cash that arrived after the close could not be read';
    expect(find.text(missing), findsNothing);
    await t.pump(const Duration(seconds: 15));
    await settle(t);
    expect(find.text(missing), findsOneWidget);
    expect(find.byType(BlSlide), findsNothing);
    await press(t, find.text('Try again').last);
    expect(find.text('Reading the day…'), findsNWidgets(2));
    await t.pump(const Duration(seconds: 90)); // the stand-in's own timers
  });

  check('a small phone with the largest text: the date stays inside its bar', (t) async {
    await open(t, []);
    t.view.physicalSize = const Size(360 * 3, 640 * 3);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pump();
    t.takeException(); // the figure rows are too narrow for the test font
    final date = find.text(dayBookDateLabel(_day));
    final bar = t.getRect(find.ancestor(of: date, matching: find.byType(Container)).first);
    final box = t.getRect(find.ancestor(of: date, matching: find.byType(FittedBox)).first);
    expect(bar.width, lessThan(360));
    expect([box.left > bar.left, box.right < bar.right], [true, true]);
  });

  check('the interest inside a loan payment is not called cash', (t) async {
    server.add('expenses', {'id': 'EXP-EMI-1', 'amount': 20, 'category': 'Interest', 'note': 'Loan interest · Shop loan', 'payment_method': 'LOAN_EMI'});
    await open(t, []);
    await t.scrollUntilVisible(find.textContaining(' · Loan payment · '), 200, scrollable: find.byType(Scrollable).first);
    expect(find.textContaining(' · Loan payment · '), findsOneWidget);
  });

  check('no bill refused: no such line', (t) async {
    await open(t, [bill('SAL-1', 500, 300)]);
    await slide(t);
    await press(t, sendNow);
    expect(lock, findsOneWidget);
    expect(find.textContaining('refused'), findsNothing);
  });

  check('a store has its own row of the day, first in the list: the all-stores one is closed', (t) async {
    server.tables['day_book']!.insert(0,
        {'id': 'ST', 'tenant_id': 'T1', 'date': _day, 'location_id': 'S1', 'opening_balance': 40, 'is_closed': true});
    await open(t, []);
    await slide(t);
    await press(t, lock);
    expect(server.saved.single, containsPair('id', 'DB'));
    expect(server.saved.single, containsPair('closing_balance', 1000));
  });

  check('other cash is in the closing saved, and named when its line is opened', (t) async {
    server.tables['accounts'] = [
      {'id': 'BANK1', 'name': 'Main bank', 'type': 'BANK', 'is_default': true},
      {'id': 'CASH1', 'name': 'Shop cash', 'type': 'CASH', 'is_default': false},
    ];
    server.add('account_transactions', {
      'id': 'T1', 'account_id': 'CASH1', 'counter_account_id': 'BANK1', 'amount': 400, 'mode': null,
      'direction': 'OUT', 'ref_type': 'TRANSFER', 'note': 'Transfer out',
    });
    await open(t, []);
    final line = find.text('Other cash out (1)'), name = find.text('Transfer to Main bank');
    expect(find.textContaining('Other cash in'), findsNothing);
    final inTheLog = name.evaluate().length;
    await press(t, line);
    expect(name, findsNWidgets(inTheLog + 1));
    await press(t, line);
    expect(name, findsNWidgets(inTheLog));
    await slide(t);
    await press(t, lock);
    expect(server.saved.single, containsPair('closing_balance', 600));
  });

  for (final cached in [false, true]) {
    test('the opening offered is of the all-stores drawer; ${cached ? 'none when the server cannot be asked' : 'not a store\'s'}', () async {
      final rows = [
        {'id': 'ST', 'tenant_id': 'T1', 'date': '2020-01-02', 'location_id': 'S1', 'opening_balance': 0, 'closing_balance': 40, 'is_closed': true},
        {'id': 'Y', 'tenant_id': 'T1', 'date': '2020-01-02', 'location_id': allStoresLocationId, 'opening_balance': 0, 'closing_balance': 700, 'is_closed': true},
      ];
      server.tables['day_book'] = rows;
      if (cached) {
        for (final r in rows) {
          await db.into(db.dayBookLocal).insert(dayBookFromServer(r));
        }
        server.down.add('day_book');
      }
      final repo = DaybookRepository(client, db);
      final list = await repo.fetchDayBookList('T1');
      final day = await repo.buildLedger(tenantId: 'T1', date: _day, dayBookList: list);
      expect(day.carried?.opening, cached ? null : 700);
      outbox.dispose();
    });
  }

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
