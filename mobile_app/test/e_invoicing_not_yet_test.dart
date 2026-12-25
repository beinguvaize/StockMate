// Nothing is connected to the invoice portal: the invoice page offers no IRN
// and shows no stored one as generated.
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
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/invoices/data/e_invoice.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart'
    show billFulfillmentProvider;
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'shop_sync_settings_test.dart' show ctxFor;
import 'support/fake_sync_transport.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
        url: 'http://fake.local',
        anonKey: 'anon',
        httpClient: MockClient((r) async => http.Response('[]', 200,
            request: r, headers: {'content-type': 'application/json'})),
        authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
        debug: false);
  });

  for (final status in [null, 'FAILED', 'NOT_APPLICABLE', 'PENDING', 'PROCESSING', 'SUCCESS']) {
    testWidgets('invoice with IRN status $status', (t) async {
      t.view.physicalSize = const Size(900, 3000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final svc = SyncService(AppDatabase.connect(NativeDatabase.memory()),
          transport: FakeSyncTransport(online: true), autoStart: false);
      final made = status == 'SUCCESS';
      await t.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => ctxFor(['OWNER'])),
          databaseProvider.overrideWithValue(svc.db),
          syncServiceProvider.overrideWithValue(svc),
          waitingBillIdsProvider.overrideWith((ref) => Stream.value(const <String>{})),
          businessProfileProvider.overrideWith((ref) async => null),
          clientsProvider.overrideWith((ref) async => const []),
          billFulfillmentProvider.overrideWith((ref, id) async => null),
        ],
        child: MaterialApp(
          home: InvoiceDetailScreen(
            invoice: Invoice(
                id: 'INV-1', invoiceNumber: 'INV/2026-27/0001', grandTotal: 100, paidAmount: 100, paymentStatus: 'PAID',
                irnStatus: status, irn: made ? 'abcdef0123456789' : null, ackNo: made ? '778899' : null,
                items: const [{'name': 'Soap', 'quantity': 1, 'rate': 100}]),
          ),
        ),
      ));
      for (var i = 0; i < 8; i++) {
        await t.pump(const Duration(milliseconds: 200));
      }
      expect(find.text('E-invoice IRN'), findsOneWidget);
      expect(find.text(kEInvoicingNotYet), findsOneWidget);
      for (final gone in ['Generate', 'Retry', 'abcdef', '778899', 'Queued for NIC', 'Worker']) {
        expect(find.textContaining(gone), findsNothing, reason: gone);
      }
      await t.pumpWidget(const SizedBox());
      svc.dispose();
      await t.pump(const Duration(seconds: 10));
    });
  }
}
