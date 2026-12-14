// The duplicate client warning on Add Client (canvas boards Phone 1, Phone 2
// and Phone 3): the sheet on "Next: address", two matches, "Add anyway" not
// asking twice, and the New sale path with a client still waiting to send.

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/clients_suppliers/data/duplicate_clients.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/add_client_screen.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/duplicate_client_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/main.dart'
    show databaseProvider, syncServiceProvider;

import 'support/fake_sync_transport.dart';

const _owner = TenantContext(
  userProfile: UserProfile(
    id: 'U1',
    email: '',
    name: 'Owner',
    roles: ['OWNER'],
    tenantId: 'T1',
  ),
  tenant: Tenant(
    id: 'T1',
    name: 'Shop',
    slug: 'shop',
    plan: 'PRO',
    status: 'ACTIVE',
  ),
);

final _ramesh = DupCandidate(
  Client(
    id: 'C1',
    name: 'Ramesh Traders',
    phone: '9845061182',
    address: 'Gandhi Bazaar',
    outstandingBalance: 2340,
  ),
  tenantId: 'T1',
);
final _ganesh = DupCandidate(
  Client(
    id: 'C2',
    name: 'Sri Ganesh Stores',
    phone: '9900145276',
    outstandingBalance: 860,
  ),
  tenantId: 'T1',
);

class _Harness {
  late AppDatabase db;
  late _RecordingSync svc;
  int checks = 0;
  Object? result = 'not popped';
}

Future<_Harness> _pump(
  WidgetTester t, {
  required Future<DupSourceResult> Function() source,
  bool fromSale = false,
  Client? editing,
}) async {
  t.view.physicalSize = const Size(400, 860);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final h = _Harness()..db = AppDatabase.connect(NativeDatabase.memory());
  h.svc = _RecordingSync(h.db);
  addTearDown(() async {
    h.svc.dispose();
    await h.db.close();
  });
  await t.pumpWidget(
    ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => _owner),
        databaseProvider.overrideWithValue(h.db),
        syncServiceProvider.overrideWithValue(h.svc),
        clientsProvider.overrideWith((ref) async => const []),
        duplicateClientSourceProvider.overrideWithValue(() {
          h.checks++;
          return source();
        }),
      ],
      // The app has the shop loaded long before Add Client opens.
      child: Consumer(
        builder: (context, ref, _) {
          ref.watch(tenantContextProvider);
          return MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () async {
                      h.result = await Navigator.of(context).push<Object?>(
                        MaterialPageRoute(
                          builder: (_) => AddClientScreen(
                            client: editing,
                            fromSale: fromSale,
                          ),
                        ),
                      );
                    },
                    child: const Text('go'),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    ),
  );
  await t.pump();
  await t.tap(find.text('go'));
  await t.pumpAndSettle();
  return h;
}

Future<void> _type(WidgetTester t, {String? name, String? phone}) async {
  final fields = find.byType(TextField);
  if (name != null) await t.enterText(fields.at(0), name);
  if (phone != null) await t.enterText(fields.at(2), phone);
  await t.pump();
}

Future<void> _tap(WidgetTester t, String label) async {
  await t.tap(find.text(label).last);
  await t.pumpAndSettle();
}

/// Every client the screen saved, in order.
Future<int> _queuedClients(WidgetTester t, _Harness h) async => h.svc.saved.length;

Future<void> _save(WidgetTester t, String label) async {
  await t.tap(find.text(label).last);
  await t.pumpAndSettle();
}

/// The save, recorded instead of written (the queue itself is covered in
/// duplicate_clients_test.dart and offline_sale_queue_test.dart).
class _RecordingSync extends SyncService {
  _RecordingSync(super.db)
      : super(transport: FakeSyncTransport(online: false), autoStart: false);
  final saved = <Map<String, dynamic>>[];
  @override
  Future<bool> upsertOnlineOrQueue(String table, Map<String, dynamic> row) async {
    saved.add(row);
    return true;
  }
}

void main() {
  testWidgets('Phone 1: one match by name shows the sheet on Next: address', (
    t,
  ) async {
    final h = await _pump(
      t,
      source: () async => (tenantId: 'T1', candidates: [_ramesh, _ganesh]),
    );
    await _type(t, name: 'Ramesh Traders', phone: '98451 20734');
    await _tap(t, 'Next: address');

    expect(t.takeException(), isNull);
    expect(
      find.text('Ramesh Traders is already in your clients'),
      findsOneWidget,
    );
    expect(
      find.text(
        'Same name as the client you are adding. Open them instead, '
        'so all their bills stay in one account.',
      ),
      findsOneWidget,
    );
    expect(find.text('98450 61182 · Gandhi Bazaar'), findsOneWidget);
    expect(find.text('Same name'), findsOneWidget);
    expect(find.text('Same phone'), findsNothing);
    expect(find.text('Owes'), findsOneWidget);
    expect(find.text('₹2,340'), findsOneWidget);
    expect(find.text('Open Ramesh Traders'), findsOneWidget);
    expect(find.text('Add anyway'), findsOneWidget);
    expect(
      find.text(
        'Two different people can share a name. Add anyway keeps both.',
      ),
      findsOneWidget,
    );

    // Open: leaves without saving, hands the client back to open.
    await _tap(t, 'Open Ramesh Traders');
    expect(find.byType(AddClientScreen), findsNothing);
    expect(h.result, isA<DupChoice>());
    expect((h.result as DupChoice).client!.id, 'C1');
    expect(await _queuedClients(t, h), 0);
  });

  testWidgets('Phone 2: two matches, each with its own Open', (t) async {
    final h = await _pump(
      t,
      source: () async => (tenantId: 'T1', candidates: [_ramesh, _ganesh]),
    );
    await _type(t, name: 'ramesh  traders', phone: '99001 45276');
    await _tap(t, 'Next: address');

    expect(t.takeException(), isNull);
    expect(find.text('2 clients look like this one'), findsOneWidget);
    expect(
      find.text(
        'One has the same name, one has the same phone number. Open '
        'the right one, or add a new client if neither is them.',
      ),
      findsOneWidget,
    );
    expect(find.text('98450 61182 · Gandhi Bazaar'), findsOneWidget);
    expect(find.text('99001 45276 · Owes ₹860'), findsOneWidget);
    expect(find.text('Open'), findsNWidgets(2));
    expect(find.textContaining('Open Ramesh'), findsNothing);
    expect(find.text('Add anyway'), findsOneWidget);
    expect(
      find.text('Two different people can share a name or a phone.'),
      findsOneWidget,
    );

    await t.tap(find.text('Open').at(1));
    await t.pumpAndSettle();
    expect((h.result as DupChoice).client!.id, 'C2');
  });

  testWidgets('more than 3 matches: 3 rows, then "and 2 more"', (t) async {
    await _pump(
      t,
      source: () async => (
        tenantId: 'T1',
        candidates: [
          for (var i = 0; i < 5; i++)
            DupCandidate(
              Client(id: 'X$i', name: 'Same Name'),
              tenantId: 'T1',
            ),
        ],
      ),
    );
    await _type(t, name: 'Same Name');
    await _tap(t, 'Next: address');
    expect(find.text('5 clients look like this one'), findsOneWidget);
    expect(find.text('Open'), findsNWidgets(3));
    expect(find.text('and 2 more'), findsOneWidget);
  });

  testWidgets('Add anyway goes on and is not asked again on Add client', (
    t,
  ) async {
    final h = await _pump(
      t,
      source: () async => (tenantId: 'T1', candidates: [_ramesh]),
    );
    await _type(t, name: 'Ramesh Traders');
    await _tap(t, 'Next: address');
    await _tap(t, 'Add anyway');

    expect(find.text('Where are they?'), findsOneWidget);
    await _tap(t, 'Next: billing');
    await _save(t, 'Add client');

    expect(t.takeException(), isNull);
    // Checked twice (Next and Add client), asked once.
    expect(h.checks, 2);
    expect(
      find.text('Ramesh Traders is already in your clients'),
      findsNothing,
    );
    expect(find.byType(AddClientScreen), findsNothing);
    expect(h.result, isNull);
    expect(await _queuedClients(t, h), 1);
  });

  testWidgets('a match that appears after step 1 is asked on Add client', (
    t,
  ) async {
    var list = <DupCandidate>[];
    final h = await _pump(
      t,
      source: () async => (tenantId: 'T1', candidates: list),
    );
    await _type(t, name: 'Ramesh Traders');
    await _tap(t, 'Next: address');
    expect(find.text('Where are they?'), findsOneWidget);
    list = [_ramesh];
    await _tap(t, 'Next: billing');
    await _save(t, 'Add client');
    expect(
      find.text('Ramesh Traders is already in your clients'),
      findsOneWidget,
    );
    expect(await _queuedClients(t, h), 0);
  });

  testWidgets('closing the sheet keeps the form, saves nothing', (t) async {
    final h = await _pump(
      t,
      source: () async => (tenantId: 'T1', candidates: [_ramesh]),
    );
    await _type(t, name: 'Ramesh Traders');
    await _tap(t, 'Next: address');
    await t.tapAt(const Offset(200, 20)); // the shade
    await t.pumpAndSettle();
    expect(find.text('Who is the client?'), findsOneWidget);
    expect(find.text('Ramesh Traders'), findsOneWidget);
    expect(await _queuedClients(t, h), 0);
  });

  testWidgets('Phone 3: from New sale, a client waiting to send', (t) async {
    final queued = DupCandidate(
      Client(
        id: 'CLI-Q',
        name: 'Lakshmi Tiffin Centre',
        phone: '9448270315',
        outstandingBalance: 0,
      ),
      tenantId: 'T1',
      queuedAt: DateTime.now().subtract(const Duration(minutes: 2, seconds: 5)),
    );
    final h = await _pump(
      t,
      fromSale: true,
      source: () async => (tenantId: 'T1', candidates: [queued]),
    );
    expect(
      find.text('From New sale. The client goes on this bill.'),
      findsOneWidget,
    );
    await _type(t, name: 'Lakshmi Tiffin Centre', phone: '94482 70315');
    await _tap(t, 'Next: address');

    expect(t.takeException(), isNull);
    expect(
      find.text('Lakshmi Tiffin Centre was added on this phone 2 minutes ago'),
      findsOneWidget,
    );
    expect(
      find.text(
        'Same name and phone. It has not reached the server yet, so '
        'it is not in the client list on other phones.',
      ),
      findsOneWidget,
    );
    expect(find.text('94482 70315 · Owes ₹0'), findsOneWidget);
    expect(find.text('Same name'), findsOneWidget);
    expect(find.text('Same phone'), findsOneWidget);
    expect(find.text('Waiting to send'), findsOneWidget);
    expect(find.text('Owes'), findsNothing);
    expect(find.textContaining('Two different people'), findsNothing);
    expect(find.text('Add anyway'), findsOneWidget);

    await _tap(t, 'Use Lakshmi Tiffin Centre on this bill');
    expect(find.byType(AddClientScreen), findsNothing);
    final c = (h.result as DupChoice).client!;
    expect(c.id, 'CLI-Q');
    expect(c.name, 'Lakshmi Tiffin Centre');
    expect(await _queuedClients(t, h), 0);
  });

  testWidgets('from Clients, the banner is not shown', (t) async {
    await _pump(
      t,
      source: () async => (tenantId: 'T1', candidates: const <DupCandidate>[]),
    );
    expect(
      find.text('From New sale. The client goes on this bill.'),
      findsNothing,
    );
  });

  testWidgets('a failed check never blocks the add', (t) async {
    final h = await _pump(t, source: () async => throw StateError('no read'));
    await _type(t, name: 'Ramesh Traders');
    await _tap(t, 'Next: address');
    expect(t.takeException(), isNull);
    expect(find.text('Where are they?'), findsOneWidget);
    await _tap(t, 'Next: billing');
    await _save(t, 'Add client');
    expect(h.checks, 2);
    expect(await _queuedClients(t, h), 1);
  });

  testWidgets('editing a client is never checked', (t) async {
    final h = await _pump(
      t,
      editing: Client(id: 'C1', name: 'Ramesh Traders'),
      source: () async => (tenantId: 'T1', candidates: [_ramesh, _ganesh]),
    );
    await _tap(t, 'Next: address');
    await _tap(t, 'Next: billing');
    await _save(t, 'Save changes');
    expect(h.checks, 0);
    expect(find.textContaining('already in your clients'), findsNothing);
  });
}
