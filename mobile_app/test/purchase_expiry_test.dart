// A purchase line with an expiry date makes ONE batch, and that batch has the
// date: online, offline, resent, killed half way, and from an older queue.

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/purchases/data/purchase_expiry.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' 
    show AuthClientOptions, EmptyLocalStorage, FlutterAuthClientOptions, PostgrestException, Supabase, SupabaseClient;

import 'support/fake_sync_transport.dart';

/// The server's product_batches: process_purchase makes the line's batch
/// (20261201_purchase_lines_save_their_tax), an upsert adds any new id.
class _Server extends FakeSyncTransport {
  final batches = <Map<String, dynamic>>[];
  bool dropDates = false;
  bool dropPurchases = false; // they never arrive; anything else does

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> p) async {
    if (dropPurchases && name == 'process_purchase') {
      throw const SocketException('Connection reset');
    }
    final had = purchases.contains(p['p_id']);
    try {
      return await super.rpc(name, p);
    } finally {
      if (name == 'process_purchase' && !had && purchases.contains(p['p_id'])) {
        batches.add({
          'id': 'server-${batches.length}', 'purchase_id': p['p_id'], 'tenant_id': p['p_tenant_id'],
          'qty_received': p['p_quantity'], 'expiry_date': null,
        });
      }
    }
  }

  @override
  Future<void> upsert(String table, Map<String, dynamic> row) async {
    await super.upsert(table, row);
    if (table != 'product_batches') return;
    batches.removeWhere((b) => b['id'] == row['id']);
    batches.add(row);
  }

  Future<int> stamp({required String purchaseId, required String tenantId, required String? expiryDate}) async {
    await super.upsert('stamp', {'id': purchaseId}); // throws when offline
    if (dropDates) throw const PostgrestException(message: 'permission denied', code: '42501');
    final hit = batches.where((b) => b['purchase_id'] == purchaseId && b['tenant_id'] == tenantId);
    for (final b in hit) {
      b['expiry_date'] = expiryDate;
    }
    return hit.length;
  }
}

Map<String, dynamic> line(String id) =>
    {'p_id': id, 'p_product_id': 'P1', 'p_quantity': 10, 'p_total_amount': 500, 'p_tenant_id': 'T1'};

/// What 1.7.x queued after process_purchase: a whole second batch.
Map<String, dynamic> oldBatch(String purchase) => {
      'id': '7d1f0c52-0000-4000-8000-000000000001', 'tenant_id': 'T1', 'product_id': 'P1', 'purchase_id': purchase,
      'supplier_id': 'S1', 'received_date': '2026-12-30', 'unit_cost': 50, 'qty_received': 10, 'qty_remaining': 10,
      'expiry_date': '2027-06-30',
    };

void main() {
  // The outbox asks who is signed in before it replays a row with a shop on
  // it. Nobody is, and nothing here can reach a server.
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((_) async => http.Response('[]', 500)),
      authOptions: const FlutterAuthClientOptions(
          localStorage: EmptyLocalStorage(), autoRefreshToken: false, detectSessionInUri: false),
    );
  });

  late AppDatabase db;
  late _Server net;
  late SyncService svc;

  SyncService start() => SyncService(db, transport: PurchaseExpiryTransport(net, net.stamp), autoStart: false);
  Future<List<SyncMutation>> jobs() =>
      (db.select(db.syncMutations)..orderBy([(t) => OrderingTerm(expression: t.id)])).get();
  Future<({bool queued, Object? expiryError})> buy(String id, {String? expiry = '2027-06-30'}) =>
      sendPurchaseLine(svc, line(id), setExpiry: true, expiryDate: expiry);
  void oneDatedBatch(String id, {String? expiry = '2027-06-30'}) {
    expect(net.batches, hasLength(1));
    expect(net.batches.single, containsPair('purchase_id', id));
    expect(net.batches.single, containsPair('qty_received', 10));
    expect(net.batches.single, containsPair('expiry_date', expiry));
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.connect(NativeDatabase.memory());
    net = _Server()..online = true;
    svc = start();
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  test('online: one batch, with the date', () async {
    final r = await buy('PUR-1');
    expect(r.queued, isFalse);
    expect(r.expiryError, isNull);
    oneDatedBatch('PUR-1');
    expect(await PendingExpiries.of('T1'), isEmpty);
  });

  test('offline: queued in order, one dated batch when the phone is back', () async {
    net.online = false;
    expect((await buy('PUR-1')).queued, isTrue);
    expect([for (final j in await jobs()) j.targetTable], ['rpc:process_purchase', 'product_batches']);
    expect(await PendingExpiries.of('T1'), isEmpty, reason: 'the outbox holds it now');
    net.online = true;
    await svc.sync(force: true);
    oneDatedBatch('PUR-1');
    expect([for (final j in await jobs()) j.status], everyElement(JobStatus.success));
  });

  test('the connection drops between the purchase and the date: the date follows', () async {
    net.commitThenTimeout.add('PUR-1'); // saved, reply lost: both are queued
    expect((await buy('PUR-1')).queued, isTrue);
    await svc.sync(force: true);
    await svc.sync(force: true); // a second pass changes nothing
    oneDatedBatch('PUR-1');
  });

  test('the purchase is queued and the signal returns at once: the date waits behind it', () async {
    net.dropPurchases = true;
    final r = await buy('PUR-1');
    expect(r.queued, isTrue);
    expect(r.expiryError, isNull);
    net.dropPurchases = false;
    await svc.sync(force: true);
    oneDatedBatch('PUR-1');
  });

  test('Save again with another date while the first is queued: the last date wins', () async {
    net.dropPurchases = true;
    await buy('PUR-1');
    await svc.sync(); // tried, now waiting for its next turn
    net.dropPurchases = false;
    await buy('PUR-1', expiry: '2027-07-31');
    await svc.sync(force: true);
    oneDatedBatch('PUR-1', expiry: '2027-07-31');
  });

  test('Save pressed again for a saved line: still one batch; the new date, or none, wins', () async {
    await buy('PUR-1');
    await buy('PUR-1', expiry: '2027-07-31');
    oneDatedBatch('PUR-1', expiry: '2027-07-31');
    await buy('PUR-1', expiry: null);
    oneDatedBatch('PUR-1', expiry: null);
  });

  test('a queue an older version left: its second batch becomes the date', () async {
    net.online = false;
    await svc.rpcOnlineOrQueue('process_purchase', line('PUR-OLD'));
    await svc.upsertOnlineOrQueue('product_batches', oldBatch('PUR-OLD'));
    net.online = true;
    await svc.sync(force: true);
    oneDatedBatch('PUR-OLD');
  });

  test('app killed after the purchase, before the date: finished on the next start, once', () async {
    await PendingExpiries.note({'purchase_id': 'PUR-1', 'tenant_id': 'T1', 'expiry_date': '2027-06-30'});
    await svc.rpcOnlineOrQueue('process_purchase', line('PUR-1'));
    svc.dispose();
    svc = start();
    await recoverExpiries(svc, 'T2'); // another shop's sign-in leaves it
    expect(net.batches.single['expiry_date'], isNull);
    await recoverExpiries(svc, 'T1');
    oneDatedBatch('PUR-1');
    expect(await PendingExpiries.of('T1'), isEmpty);
  });

  test('app killed with the purchase queued, started offline: the date is queued behind it', () async {
    net.online = false;
    await PendingExpiries.note({'purchase_id': 'PUR-1', 'tenant_id': 'T1', 'expiry_date': '2027-06-30'});
    await svc.rpcOnlineOrQueue('process_purchase', line('PUR-1'));
    await recoverExpiries(svc, 'T1');
    net.online = true;
    await svc.sync(force: true);
    oneDatedBatch('PUR-1');
  });

  test('a purchase that never reached the server: its note is dropped, nothing is made', () async {
    await PendingExpiries.note({'purchase_id': 'PUR-1', 'tenant_id': 'T1', 'expiry_date': '2027-06-30'});
    await recoverExpiries(svc, 'T1');
    expect(net.batches, isEmpty);
    expect(await jobs(), isEmpty);
    expect(await PendingExpiries.of('T1'), isEmpty);
  });

  test('a refused purchase keeps its date: shown as not saved, and Retry saves both', () async {
    net.online = false;
    await buy('PUR-1');
    net
      ..online = true
      ..refuse['PUR-1'] = 'Access denied';
    await svc.sync(force: true);
    expect([for (final j in await jobs()) j.status], everyElement(JobStatus.failed));
    expect((await jobs()).last.lastError, contains('expiry date is not saved'));
    expect(net.batches, isEmpty);
    net.refuse.clear();
    await svc.retryFailed();
    oneDatedBatch('PUR-1');
  });

  test('killed while its purchase waits refused: the date waits with it, and Retry saves both', () async {
    net.online = false;
    await PendingExpiries.note({'purchase_id': 'PUR-1', 'tenant_id': 'T1', 'expiry_date': '2027-06-30'});
    await svc.rpcOnlineOrQueue('process_purchase', line('PUR-1'));
    net
      ..online = true
      ..refuse['PUR-1'] = 'Access denied';
    await svc.sync(force: true);
    await recoverExpiries(svc, 'T1');
    await svc.sync(force: true);
    expect([for (final j in await jobs()) j.status], everyElement(JobStatus.failed));
    net.refuse.clear();
    await svc.retryFailed();
    await svc.sync(force: true);
    oneDatedBatch('PUR-1');
  });

  test('the purchase refused at Save throws; a refused date is handed back, the purchase stands', () async {
    net.refuse['PUR-1'] = 'Access denied';
    await expectLater(buy('PUR-1'), throwsA(isA<PostgrestException>()));
    expect(net.batches, isEmpty);
    net.dropDates = true;
    final r = await buy('PUR-2');
    expect(r.expiryError, isA<PostgrestException>());
    expect(net.purchases, {'PUR-2'});
  });

  test('no date: only the purchase is sent', () async {
    await sendPurchaseLine(svc, line('PUR-1'), setExpiry: false);
    oneDatedBatch('PUR-1', expiry: null);
    expect(net.updates, isEmpty);
  });

  test('any other row, and a batch of no purchase, goes through as it is', () async {
    await svc.upsertOnlineOrQueue('clients', {'id': 'C1'});
    await svc.upsertOnlineOrQueue('product_batches', {'id': 'B1', 'tenant_id': 'T1'});
    expect(net.updates, ['upsert:clients:C1', 'upsert:product_batches:B1']);
  });

  test('the real request only updates the date, by purchase and shop; it never inserts', () async {
    final seen = <http.Request>[];
    final client = SupabaseClient('http://fake.local', 'anon',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
        httpClient: MockClient((r) async {
          seen.add(r);
          return http.Response('[{"id":"b1"}]', 200, request: r, headers: {'content-type': 'application/json'});
        }));
    final n = await supabaseStampExpiry(() => client)(
        purchaseId: 'PUR-1', tenantId: 'T1', expiryDate: '2027-06-30');
    expect(n, 1);
    final r = seen.single;
    expect(r.method, 'PATCH');
    expect(r.url.path, endsWith('/product_batches'));
    expect(r.url.queryParameters, {'purchase_id': 'eq.PUR-1', 'tenant_id': 'eq.T1', 'select': 'id'});
    expect(jsonDecode(r.body), {'expiry_date': '2027-06-30'});
  });

  test('the app is wired this way, and no screen adds a batch itself', () {
    expect(File('lib/main.dart').readAsStringSync(), contains('transport: PurchaseExpiryTransport('));
    final direct = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') &&
            RegExp(r"(upsertOnlineOrQueue|targetTable:|from)\(?\s*'product_batches'\)?\s*(,|\.(insert|upsert))").hasMatch(f.readAsStringSync()))
          f.path
    ];
    expect(direct, isEmpty);
  });
}
