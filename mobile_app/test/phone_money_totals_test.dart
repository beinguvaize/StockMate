// Money totals built from rows the phone reads itself. The server answers at
// most 1,000 rows a request, so each of these reads a stand-in that does the
// same: a total taken from one request is short.

import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/features/accounts/presentation/providers/accounts_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/dashboard/presentation/providers/telemetry_provider.dart';
import 'package:mobile_app/features/estimates/presentation/providers/estimates_provider.dart';
import 'package:mobile_app/features/finance/presentation/providers/finance_provider.dart';
import 'package:mobile_app/features/hr/presentation/providers/hr_provider.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/reports/data/read_all_rows.dart';
import 'package:mobile_app/features/returns/presentation/providers/returns_provider.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const cap = 1000;
final tables = <String, List<Map<String, dynamic>>>{};

/// What get_account_balances answers; null refuses it.
Object? balances;

/// A table whose pages after the first are refused.
String? failLaterPages;

const owner = TenantContext(
  userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

bool _matches(Map<String, dynamic> row, String column, String filter) {
  if (filter == 'is.null') return row[column] == null;
  final dot = filter.indexOf('.');
  final op = filter.substring(0, dot);
  final v = filter.substring(dot + 1);
  final have = '${row[column]}';
  switch (op) {
    case 'eq':
      return row[column] != null && have == v;
    case 'gte':
      return row[column] != null && have.compareTo(v) >= 0;
    case 'lte':
      return row[column] != null && have.compareTo(v) <= 0;
    case 'lt':
      return row[column] != null && have.compareTo(v) < 0;
    case 'in':
      return v.substring(1, v.length - 1).split(',').map((s) => s.replaceAll('"', '')).contains(have);
  }
  return true;
}

Future<http.Response> serve(http.Request r) async {
  http.Response json(Object? body, [int code = 200]) => http.Response(jsonEncode(body), code,
      request: r, headers: {'content-type': 'application/json'});
  final name = r.url.pathSegments.last;
  if (r.url.path.contains('/rpc/')) {
    if (name == 'get_account_balances' && balances != null) return json(balances);
    return json({'code': 'PGRST202', 'message': 'no function'}, 404);
  }
  final q = r.url.queryParameters;
  final offset = int.parse(q['offset'] ?? '0');
  if (name == failLaterPages && offset > 0) return json({'message': 'down'}, 500);
  var rows = tables[name] ?? const <Map<String, dynamic>>[];
  r.url.queryParametersAll.forEach((column, filters) {
    if (const ['select', 'order', 'offset', 'limit', 'or'].contains(column)) return;
    rows = [
      for (final row in rows)
        if (filters.every((f) => _matches(row, column, f))) row
    ];
  });
  // The one `or` asked here: bills not paid, voided or failed.
  if (q['or'] != null) {
    rows = [
      for (final row in rows)
        if (!const ['PAID', 'VOIDED', 'FAILED'].contains(row['paymentStatus'])) row
    ];
  }
  final asked = int.tryParse(q['limit'] ?? '') ?? cap;
  return json(rows.skip(offset).take(asked < cap ? asked : cap).toList());
}

List<Map<String, dynamic>> many(int n, Map<String, dynamic> Function(int i) row) =>
    [for (var i = 0; i < n; i++) {'id': 'r${'$i'.padLeft(5, '0')}', 'tenant_id': 'T1', ...row(i)}];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late ProviderContainer c;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient(serve),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });

  setUp(() {
    tables.clear();
    balances = null;
    failLaterPages = null;
    db = AppDatabase.connect(NativeDatabase.memory());
    c = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(db),
      tenantContextProvider.overrideWith((ref) async => owner),
    ]);
  });

  tearDown(() async {
    c.dispose();
    await db.close();
  });

  Future<T> read<T>(Refreshable<Future<T>> p, ProviderListenable<AsyncValue<T>> keep) {
    c.listen(keep, (_, _) {});
    return c.read(p);
  }

  test('account balances are the server\'s, over every cash-book row', () async {
    tables['accounts'] = [
      {'id': 'CASH', 'tenant_id': 'T1', 'name': 'Cash', 'type': 'CASH', 'is_default': true}
    ];
    tables['account_transactions'] = many(2500, (i) => {'account_id': 'CASH', 'direction': 'IN', 'amount': 1});
    balances = {
      'accounts': [
        {'id': 'CASH', 'balance': 2500}
      ]
    };
    final a = await read(accountsProvider.future, accountsProvider);
    expect(a.single.balance, 2500);
  });

  test('balances that cannot be read are an error, not an empty or short list', () async {
    tables['accounts'] = [
      {'id': 'CASH', 'tenant_id': 'T1', 'name': 'Cash', 'type': 'CASH'}
    ];
    await expectLater(read(accountsProvider.future, accountsProvider), throwsA(anything));
  });

  Map<String, dynamic> bill(int i, {String client = 'C1', String status = 'UNPAID'}) => {
        'shopId': client,
        'totalAmount': 10,
        'paidAmount': 0,
        'paymentStatus': status,
        'date': '2026-01-01',
      };

  test('every unpaid bill and every bill of a client is read', () async {
    tables['sales'] = [
      ...many(2400, (i) => bill(i)),
      {'id': 'paid', 'tenant_id': 'T1', ...bill(0, status: 'PAID')},
    ];
    expect(await read(openBillsProvider.future, openBillsProvider), hasLength(2400));
    expect(await read(clientSalesProvider('C1').future, clientSalesProvider('C1')), hasLength(2401));
  });

  test('a client\'s bills read only in part are an error', () async {
    tables['sales'] = many(2400, (i) => bill(i));
    failLaterPages = 'sales';
    await expectLater(read(clientSalesProvider('C1').future, clientSalesProvider('C1')),
        throwsA(isA<ReportReadIncomplete>()));
  });

  test('the receipts of a client with many bills are all read', () async {
    tables['sales'] = many(250, (i) => bill(i));
    tables['account_transactions'] = many(1500,
        (i) => {'ref_type': 'SALE', 'ref_id': 'r${'${i % 250}'.padLeft(5, '0')}', 'amount': 1});
    final got = await read(saleReceiptsForClientProvider('C1').future, saleReceiptsForClientProvider('C1'));
    expect(got, hasLength(1500));
  });

  test('expenses: all of them, not the newest 100 or 1,000', () async {
    tables['expenses'] = many(1300, (i) => {'amount': 1, 'date': '2026-01-01', 'category': 'Rent'});
    final got = await read(expensesProvider.future, expensesProvider);
    expect(got.fold<double>(0, (t, e) => t + (e.amount ?? 0)), 1300);
  });

  test('supplier owed, their ages and the delete sheet\'s figure use every bill', () async {
    tables['purchases'] = many(2300, (i) => {'supplier_id': 'S1', 'total_amount': 10, 'paid_amount': 0, 'date': '2026-01-01'});
    tables['supplier_payments'] = many(1100, (i) => {'supplier_id': 'S1', 'amount': 1});
    final owed = await read(supplierOutstandingProvider.future, supplierOutstandingProvider);
    expect(owed!['S1'], 23000 - 1100);
    final age = await read(supplierAgingProvider.future, supplierAgingProvider);
    expect(age!['S1']!.total, 23000);
    expect(await c.read(moneyActionsProvider).supplierOwed('T1', 'S1'), 23000 - 1100);
  });

  test('purchases, payments received, invoices, estimates, pay runs and returns are read to the end', () async {
    tables['purchases'] = many(1200, (i) => {'total_amount': 1, 'date': '2026-01-01'});
    tables['client_payments'] = many(1200, (i) => {'client_id': 'C1', 'amount': 1, 'date': '2026-01-01'});
    tables['invoices'] = many(1200, (i) => {'grand_total': 1, 'invoice_date': '2026-01-01'});
    tables['estimates'] = many(1200, (i) => {'grand_total': 1});
    tables['payroll'] = many(1200, (i) => {'period': '2026-01', 'items': [{'employeeId': 'E1', 'net': 1}]});
    tables['sales_returns'] = many(1200, (i) => {'total_amount': 1, 'date': '2026-01-01'});
    expect(await read(purchasesProvider('T1').future, purchasesProvider('T1')), hasLength(1200));
    expect(await read(clientPaymentsProvider.future, clientPaymentsProvider), hasLength(1200));
    expect(await read(invoicesProvider.future, invoicesProvider), hasLength(1200));
    expect(await read(estimatesProvider.future, estimatesProvider), hasLength(1200));
    expect(await read(payrollRecordsProvider.future, payrollRecordsProvider), hasLength(1200));
    expect(await read(salesReturnsProvider('T1').future, salesReturnsProvider('T1')), hasLength(1200));
  });

  test('today\'s figures on Home count every row', () async {
    tables['sales'] = many(1500, (i) => {'totalAmount': 1, 'date': '2026-03-05', 'created_at': '2026-03-05T05:00:00Z'});
    tables['expenses'] = many(1100, (i) => {'amount': 1, 'date': '2026-03-05'});
    tables['purchases'] = many(1100, (i) => {'total_amount': 1, 'date': '2026-03-05'});
    final m = await fetchOnlineMetrics(Supabase.instance.client, 'T1', DateTime(2026, 3, 5, 18));
    expect(m.todaySales, 1500);
    expect(m.todayExpenses, 1100);
    expect(m.todayPurchases, 1100);
  });
}
