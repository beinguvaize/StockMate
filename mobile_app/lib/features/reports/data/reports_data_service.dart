import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/reports/data/gstr1_outward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_inward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_setoff.dart';
import 'package:mobile_app/features/reports/data/gstr3b_outward.dart';
import 'package:mobile_app/features/reports/data/read_all_rows.dart';

class ReportsDataService {
  Future<List<Map<String, dynamic>>> fetchSales({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    return readAllRows(
        'bills',
        (first, last) => supabase
            .from('sales')
            .select('id, date, totalAmount, totalCogs, customerInfo, items, paymentMethod, paymentStatus, status, voided_at, note').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .gte('date', from)
            .lte('date', to)
            .order('id', ascending: true)
            .range(first, last));
  }

  Future<List<Map<String, dynamic>>> fetchInvoices({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    return readAllRows(
        'invoices',
        (first, last) => supabase
            .from('invoices')
            .select(
                // client_gstin is what GSTR-1 sorts B2B from B2C on. It was not
                // selected, so every invoice read as B2C and the B2B tab was
                // always empty.
                'id, sale_id, client_id, client_name, client_gstin, invoice_number, invoice_date, date, due_date, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount, is_interstate, items, payment_status, status').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .gte('invoice_date', from)
            .lte('invoice_date', to)
            .order('id', ascending: true)
            .range(first, last));
  }

  /// GSTR-3B outward tax from the server (get_gstr3b_outward), the same
  /// figures the web shows. A failed read throws with the server's reason.
  Future<Gstr3bOutward> fetchGstr3bOutward({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    final data = await supabase.rpc('get_gstr3b_outward',
        params: {'p_tenant_id': tenantId, 'p_from': from, 'p_to': to});
    return Gstr3bOutward.fromJson(data);
  }

  /// GSTR-3B section 4 from the server (get_gstr3b_inward): the GST each
  /// purchase bill saved, the same figures the web shows.
  Future<Gstr3bInward> fetchGstr3bInward({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    final data = await supabase.rpc('get_gstr3b_inward',
        params: {'p_tenant_id': tenantId, 'p_from': from, 'p_to': to});
    return Gstr3bInward.fromJson(data);
  }

  /// GSTR-3B net tax to pay from the server (get_gstr3b_setoff): credit set
  /// off by Sec 49 / Rule 88A, the same figure the web shows.
  Future<Gstr3bSetoff> fetchGstr3bSetoff({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    final data = await supabase.rpc('get_gstr3b_setoff',
        params: {'p_tenant_id': tenantId, 'p_from': from, 'p_to': to});
    return Gstr3bSetoff.fromJson(data);
  }

  /// GSTR-1 per bill from the server (get_gstr1_outward), the same figures
  /// the web shows and the same rule as GSTR-3B 3.1.
  Future<Gstr1Outward> fetchGstr1Outward({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    final data = await supabase.rpc('get_gstr1_outward',
        params: {'p_tenant_id': tenantId, 'p_from': from, 'p_to': to});
    return Gstr1Outward.fromJson(data);
  }

  Future<List<Map<String, dynamic>>> fetchClients({
    required String tenantId,
  }) async {
    return readAllRows(
        'clients',
        (first, last) => supabase
            .from('clients')
            .select().isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .order('id', ascending: true)
            .range(first, last));
  }

  Future<List<Map<String, dynamic>>> fetchSuppliers({
    required String tenantId,
  }) async {
    return readAllRows(
        'suppliers',
        (first, last) => supabase
            .from('suppliers')
            .select().isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .order('id', ascending: true)
            .range(first, last));
  }

  Future<List<Map<String, dynamic>>> fetchPurchases({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    return readAllRows(
        'purchases',
        (first, last) => supabase
            .from('purchases')
            .select('id, date, supplier_id, supplier_name, quantity, total_amount, payment_type, notes').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .gte('date', from)
            .lte('date', to)
            .order('id', ascending: true)
            .range(first, last));
  }

  Future<List<Map<String, dynamic>>> fetchExpenses({
    required String tenantId,
    required String from,
    required String to,
  }) async {
    return readAllRows(
        'expenses',
        (first, last) => supabase
            .from('expenses')
            .select('id, date, category, note, amount').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .gte('date', from)
            .lte('date', to)
            .order('id', ascending: true)
            .range(first, last));
  }

  Future<List<Map<String, dynamic>>> fetchProducts({
    required String tenantId,
  }) async {
    return readAllRows(
        'products',
        (first, last) => supabase
            .from('products')
            .select('id, sku, name, category, stock, costPrice, sellingPrice, lowStockThreshold, unit, created_at').isFilter('deleted_at', null)
            .eq('tenant_id', tenantId)
            .order('id', ascending: true)
            .range(first, last));
  }
}

final reportsDataServiceProvider =
    Provider<ReportsDataService>((ref) => ReportsDataService());
