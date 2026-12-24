// The duplicate client warning's match rule, the read of the send queue, and
// the promise behind "Use <name> on this bill": a bill for a client still
// waiting to send is sent after that client.

import 'dart:convert';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart'
    show AppDatabase, SyncMutation, SyncMutationsCompanion;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/clients_suppliers/data/duplicate_clients.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/duplicate_client_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;

import 'support/fake_sync_transport.dart';

DupCandidate cand(String id, String name,
        {String? phone, String tenant = 'T1', bool deleted = false, DateTime? queuedAt}) =>
    DupCandidate(Client(id: id, name: name, phone: phone),
        tenantId: tenant, deleted: deleted, queuedAt: queuedAt);

List<String> ids(List<DupMatch> m) => [for (final x in m) x.id];

List<DupMatch> find(String name, String phone, List<DupCandidate> c,
        {bool editing = false}) =>
    findDuplicateClients(
        name: name, phone: phone, tenantId: 'T1', candidates: c, editing: editing);

SyncMutation row(int id, String action, Map<String, dynamic> p,
        {String status = JobStatus.pending, String table = 'clients', DateTime? at}) =>
    SyncMutation(
      id: id,
      targetTable: table,
      action: action,
      payload: jsonEncode(p),
      createdAt: at ?? DateTime(2026, 12, 13, 10),
      isSynced: false,
      status: status,
      attempts: 0,
      nextAttemptAt: DateTime(2026, 12, 13, 10),
    );

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

/// Every call that reached the fake server, upserts and RPCs in one order.
class _OrderedNet extends FakeSyncTransport {
  _OrderedNet() : super(online: false);
  final order = <String>[];
  @override
  Future<void> upsert(String table, Map<String, dynamic> row) async {
    await super.upsert(table, row);
    order.add('upsert:$table:${row['id']}');
  }

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    final r = await super.rpc(name, params);
    order.add('$name:${params['p_shop_id']}');
    return r;
  }
}

void main() {
  group('match rule', () {
    final list = [
      cand('C1', 'Ramesh Traders', phone: '98450 61182'),
      cand('C2', 'Sri Ganesh Stores', phone: '9900145276'),
    ];

    test('name ignores capitals, ends and runs of spaces', () {
      expect(ids(find('ramesh  traders', '', list)), ['C1']);
      expect(ids(find('  RAMESH TRADERS ', '', list)), ['C1']);
      expect(ids(find('Ramesh\tTraders', '', list)), ['C1']);
      expect(find('Ramesh Trader', '', list), isEmpty);
    });

    test('phone matches on the last 10 digits, whatever the format', () {
      final m = find('Someone New', '+91 98450 61182', list);
      expect(ids(m), ['C1']);
      expect(m.single.samePhone, isTrue);
      expect(m.single.sameName, isFalse);
      expect(ids(find('X', '9845061182', list)), ['C1']);
      expect(ids(find('X', '098450-61182', list)), ['C1']);
      expect(ids(find('X', '+91 99001 45276', list)), ['C2']);
    });

    test('a phone shorter than 10 digits is not checked', () {
      expect(find('Someone New', '61182', list), isEmpty);
      expect(find('Someone New', '984506118', list), isEmpty);
      // ... nor is a stored phone that is too short
      expect(
          find('X', '1234561182', [cand('C3', 'Y', phone: '61182')]), isEmpty);
    });

    test('name and phone can match two different clients', () {
      final m = find('ramesh traders', '99001 45276', list);
      expect(ids(m), ['C1', 'C2']);
      expect(m[0].sameName && !m[0].samePhone, isTrue);
      expect(!m[1].sameName && m[1].samePhone, isTrue);
    });

    test('a client matching on both comes first', () {
      final m = find('Sri Ganesh Stores', '9845061182', [
        ...list,
        cand('C4', 'Sri Ganesh Stores', phone: '9845061182'),
      ]);
      expect(ids(m), ['C4', 'C2', 'C1']);
    });

    test('deleted clients and other shops never match', () {
      expect(
          find('Ramesh Traders', '', [
            cand('D1', 'Ramesh Traders', deleted: true),
            cand('O1', 'Ramesh Traders', tenant: 'T2'),
          ]),
          isEmpty);
    });

    test('editing a client checks nothing', () {
      expect(find('Ramesh Traders', '9845061182', list, editing: true), isEmpty);
    });

    test('one row per client even if a source repeats it', () {
      expect(ids(find('Ramesh Traders', '', [list[0], list[0]])), ['C1']);
    });
  });

  group('send queue read', () {
    test('owed client upserts become candidates, marked waiting', () {
      final at = DateTime(2026, 12, 13, 9, 58);
      final q = queuedClientCandidates([
        row(1, 'upsert', {'id': 'CLI-1', 'tenant_id': 'T1', 'name': 'Lakshmi Tiffin Centre', 'phone': '9448270315'}, at: at),
        row(2, 'upsert', {'id': 'CLI-2', 'tenant_id': 'T1', 'name': 'Sent Already'}, status: JobStatus.success),
        row(3, 'upsert', {'id': 'CLI-3', 'tenant_id': 'T1', 'name': 'Refused'}, status: JobStatus.failed),
        row(4, 'rpc', {'p_id': 'SAL-1'}, table: 'sales'),
      ]);
      expect([for (final c in q) c.client.id], ['CLI-1']);
      expect(q.single.waitingToSend, isTrue);
      expect(q.single.queuedAt, at);
      expect(q.single.tenantId, 'T1');
      expect(q.single.client.outstandingBalance, 0);
    });

    test('a queued delete, or deleted_at, removes it', () {
      final q = queuedClientCandidates([
        row(1, 'upsert', {'id': 'CLI-1', 'tenant_id': 'T1', 'name': 'A'}),
        row(2, 'delete', {'id': 'CLI-1'}),
        row(3, 'upsert', {'id': 'CLI-2', 'tenant_id': 'T1', 'name': 'B', 'deleted_at': '2026-12-13'}),
      ]);
      expect(find('A', '', q), isEmpty);
      expect(find('B', '', q), isEmpty);
    });

    test('a client the list already has is not "waiting to send"', () {
      final q = queuedClientCandidates([
        row(1, 'upsert', {'id': 'CLI-1', 'tenant_id': 'T1', 'name': 'A'}),
      ], listed: {'CLI-1'});
      expect(q, isEmpty);
    });

    test('a broken payload is skipped, not fatal', () {
      final bad = SyncMutation(
          id: 1, targetTable: 'clients', action: 'upsert', payload: '{oops',
          createdAt: DateTime(2026), isSynced: false, status: JobStatus.pending,
          attempts: 0, nextAttemptAt: DateTime(2026));
      expect(queuedClientCandidates([bad]), isEmpty);
    });
  });

  group('wording helpers', () {
    test('phone shown as 5 + 5', () {
      expect(showPhone('9845061182'), '98450 61182');
      expect(showPhone('+91 98450 61182'), '+91 98450 61182');
      expect(showPhone(''), '');
    });
    test('added ago', () {
      final now = DateTime(2026, 12, 13, 10);
      expect(addedAgo(now.subtract(const Duration(seconds: 20)), now), 'just now');
      expect(addedAgo(now.subtract(const Duration(minutes: 1)), now), '1 minute ago');
      expect(addedAgo(now.subtract(const Duration(minutes: 2)), now), '2 minutes ago');
      expect(addedAgo(now.subtract(const Duration(hours: 3)), now), '3 hours ago');
      expect(addedAgo(now.subtract(const Duration(days: 2)), now), '2 days ago');
    });
  });

  group('sources, offline', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.connect(NativeDatabase.memory()));
    tearDown(() => db.close());

    test('reads the client list and the queue, and only reads', () async {
      final net = FakeSyncTransport(online: false);
      final svc = SyncService(db, transport: net, autoStart: false);
      addTearDown(svc.dispose);
      await svc.upsertOnlineOrQueue('clients', {
        'id': 'CLI-Q', 'tenant_id': 'T1', 'name': 'Lakshmi Tiffin Centre', 'phone': '9448270315',
      });
      Future<List<SyncMutation>> all() => (db.select(db.syncMutations)
            ..orderBy([(t) => OrderingTerm(expression: t.id)]))
          .get();
      final before = await all();

      final c = ProviderContainer(overrides: [
        databaseProvider.overrideWithValue(db),
        tenantContextProvider.overrideWith((ref) async => _owner),
        clientsProvider.overrideWith((ref) async =>
            [Client(id: 'C1', name: 'Ramesh Traders', phone: '9845061182')]),
      ]);
      addTearDown(c.dispose);
      final src = await c.read(duplicateClientSourceProvider)();
      expect(src.tenantId, 'T1');
      final m = find('lakshmi tiffin centre', '94482 70315', src.candidates);
      expect(ids(m), ['CLI-Q']);
      expect(m.single.candidate.waitingToSend, isTrue);
      expect(ids(find('Ramesh Traders', '', src.candidates)), ['C1']);

      final after = await all();
      expect([for (final r in after) '${r.id}:${r.status}:${r.payload}'],
          [for (final r in before) '${r.id}:${r.status}:${r.payload}']);
    });

    test('the queue still counts when the client list cannot be read',
        () async {
      await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
          targetTable: 'clients',
          action: 'upsert',
          payload: jsonEncode({'id': 'CLI-Q', 'tenant_id': 'T1', 'name': 'A B'}),
          rpcName: const Value(null)));
      final c = ProviderContainer(overrides: [
        databaseProvider.overrideWithValue(db),
        tenantContextProvider.overrideWith((ref) async => _owner),
        clientsProvider.overrideWith((ref) async => throw StateError('offline')),
      ]);
      addTearDown(c.dispose);
      final src = await c.read(duplicateClientSourceProvider)();
      expect(ids(find('a b', '', src.candidates)), ['CLI-Q']);
    });

    test('nothing readable at all is an error the caller logs', () async {
      final c = ProviderContainer(overrides: [
        databaseProvider.overrideWithValue(db),
        tenantContextProvider.overrideWith((ref) async => _owner),
        clientsProvider.overrideWith((ref) async => throw StateError('offline')),
      ]);
      addTearDown(c.dispose);
      await expectLater(c.read(duplicateClientSourceProvider)(), throwsStateError);
    });
  });

  test('a bill for a client still waiting to send goes after that client',
      () async {
    final db = AppDatabase.connect(NativeDatabase.memory());
    addTearDown(db.close);
    final net = _OrderedNet();
    final svc = SyncService(db, transport: net, autoStart: false);
    addTearDown(svc.dispose);

    // Added offline: only in the queue.
    expect(
        await svc.upsertOnlineOrQueue(
            // No tenant_id: stamping it reads the signed-in user, which a
            // unit test has not got. The order is the same either way.
            'clients', {'id': 'CLI-Q', 'name': 'Lakshmi Tiffin Centre'}),
        isTrue);
    // Back online before the bill is rung: the bill still queues behind it.
    net.online = true;
    expect(
        await svc.rpcOnlineOrQueue('process_sale', {
          'p_id': 'SAL-1', 'p_shop_id': 'CLI-Q', 'p_items': const [],
          'p_total_amount': 10,
        }),
        isTrue);
    await svc.sync(force: true);
    expect(net.order, ['upsert:clients:CLI-Q', 'process_sale:CLI-Q']);
  });
}
