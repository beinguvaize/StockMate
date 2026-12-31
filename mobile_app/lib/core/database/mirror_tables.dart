// The phone's offline cache: 18 server tables mirrored into Drift.
//
// One mapping per table (server row -> Drift row), shared by the old full
// pull (SyncService.pullSync, still used against a server with no probe) and
// the delta sync, which fetches only the rows that changed (delta_sync.dart).
// Each spec says what the old pull selected, how many it kept, and whether
// the table can be hard-deleted (its deletions then arrive as tombstones).

import 'dart:convert';

import 'package:drift/drift.dart';

import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/delta_sync.dart';

DateTime? _ts(dynamic v) => v == null ? null : DateTime.tryParse(v.toString());
double _d(dynamic v) => (v as num?)?.toDouble() ?? 0;
double? _dn(dynamic v) => (v as num?)?.toDouble();
DateTime _day(dynamic raw) => raw is String
    ? DateTime.tryParse(raw) ?? DateTime.now()
    : (raw as DateTime? ?? DateTime.now());

/// A server products row as the local products table holds it.
ProductsCompanion productFromServer(Map<String, dynamic> item) =>
    ProductsCompanion.insert(
      id: item['id'],
      tenantId: item['tenant_id'],
      name: item['name'],
      sku: Value(item['sku']),
      category: Value(item['category']),
      unit: Value(item['unit']),
      secondaryUnit: Value(item['secondary_unit'] as String?),
      conversionFactor: Value((item['conversion_factor'] as num?)?.toDouble()),
      costPrice: Value((item['costPrice'] ?? 0).toDouble()),
      sellingPrice: Value((item['sellingPrice'] ?? 0).toDouble()),
      stock: Value((item['stock'] ?? 0).toDouble()),
      taxRate: Value((item['taxRate'] ?? 0).toDouble()),
      cessRate: Value((item['cess_rate'] ?? 0).toDouble()),
      hsnCode: Value(item['hsn_code']),
      image: Value(item['image']),
      barcode: Value(item['barcode'] as String?),
    );

ClientsCompanion clientFromServer(Map<String, dynamic> i) => ClientsCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      name: (i['name'] as String?) ?? '',
      email: Value(i['email'] as String?),
      phone: Value(i['phone'] as String?),
      address: Value(i['address'] as String?),
      balance: Value(_d(i['balance'])),
      outstandingBalance: Value(_d(i['outstanding_balance'])),
    );

SuppliersCompanion supplierFromServer(Map<String, dynamic> i) => SuppliersCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      name: (i['name'] as String?) ?? '',
      contactPerson: Value(i['contact_person'] as String?),
      phone: Value(i['phone'] as String?),
      balance: Value(_d(i['balance'])),
    );

InvoicesCompanion invoiceFromServer(Map<String, dynamic> i) => InvoicesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      invoiceNumber: Value(i['invoice_number'] as String?),
      clientId: Value(i['client_id'] as String?),
      clientName: Value(i['client_name'] as String?),
      saleId: Value(i['sale_id'] as String?),
      invoiceDate: Value(i['invoice_date']?.toString()),
      dueDate: Value(i['due_date']?.toString()),
      taxableAmount: Value(_d(i['taxable_amount'])),
      grandTotal: Value(_d(i['grand_total'])),
      paidAmount: Value(_d(i['paid_amount'])),
      paymentStatus: Value(i['payment_status'] as String?),
      irn: Value(i['irn'] as String?),
      irnStatus: Value(i['irn_status'] as String?),
      ackNo: Value(i['ack_no'] as String?),
      signedQr: Value(i['signed_qr'] as String?),
      itemsJson: Value(i['items'] == null ? null : jsonEncode(i['items'])),
    );

BusinessProfileLocalCompanion businessProfileFromServer(Map<String, dynamic> i) =>
    BusinessProfileLocalCompanion.insert(
      tenantId: i['tenant_id'] as String,
      name: Value(i['name'] as String?),
      address: Value(i['address'] as String?),
      phone: Value(i['phone'] as String?),
      email: Value(i['email'] as String?),
      currency: Value(i['currency'] as String?),
      gstNo: Value(i['gst_no'] as String?),
      panNo: Value(i['pan_no'] as String?),
      upiId: Value(i['upi_id'] as String?),
      invoiceTerms: Value(i['invoice_terms'] as String?),
      footerMessage: const Value(null),
      autoIrnEnabled: const Value(false),
    );

SalesCompanion saleFromServer(Map<String, dynamic> i) => SalesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      clientId: Value(i['shopId'] as String?),
      paymentMethod: (i['paymentMethod'] as String?) ?? 'CASH',
      paymentStatus: (i['paymentStatus'] as String?) ?? 'PAID',
      subtotal: _d(i['subtotal']),
      tax: _d(i['tax']),
      totalAmount: _d(i['totalAmount']),
      paidAmount: Value(_d(i['paidAmount'])),
      date: _day(i['date']),
      itemsJson: i['items'] == null ? '[]' : jsonEncode(i['items']),
      // Billed time when known (see Sale.fromJson).
      createdAt: Value(_ts(i['sold_at'] ?? i['created_at'])),
      customerInfoJson:
          Value(i['customerInfo'] == null ? null : jsonEncode(i['customerInfo'])),
      // Absent on a server older than 20270104: 0, which is what it means.
      receiptPaid: Value(_d(i['receipt_paid'])),
    );

ExpensesCompanion expenseFromServer(Map<String, dynamic> i) => ExpensesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      category: (i['category'] as String?) ?? '',
      amount: _d(i['amount']),
      note: Value(i['note'] as String?),
      date: _day(i['date']),
      createdAt: Value(_ts(i['created_at'])),
    );

PurchasesCompanion purchaseFromServer(Map<String, dynamic> i) => PurchasesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      supplierId: Value(i['supplier_id'] as String?),
      // purchases.product_id was dropped server-side; it duplicated
      // linked_product_id and drifted whenever a purchase was re-linked.
      productId: Value(i['linked_product_id'] as String?),
      quantity: _d(i['quantity']),
      totalAmount: _d(i['total_amount']),
      date: _day(i['date']),
      paymentType: Value(i['payment_type'] as String?),
      createdAt: Value(_ts(i['created_at'])),
    );

DayBookLocalCompanion dayBookFromServer(Map<String, dynamic> i) => DayBookLocalCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      date: i['date'] as String,
      locationId: Value(i['location_id'] as String?),
      openingBalance: Value(_dn(i['opening_balance'])),
      closingBalance: Value(_dn(i['closing_balance'])),
      totalSales: Value(_dn(i['total_sales'])),
      totalExpenses: Value(_dn(i['total_expenses'])),
      isClosed: Value((i['is_closed'] as bool?) ?? false),
      closedAt: Value(_ts(i['closed_at'])),
      closedBy: Value(i['closed_by'] as String?),
      physicalCash: Value(_dn(i['physical_cash'])),
      variance: Value(_dn(i['variance'])),
      updatedAt: Value(_ts(i['updated_at'])),
    );

ClientPaymentsCompanion clientPaymentFromServer(Map<String, dynamic> i) =>
    ClientPaymentsCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      clientId: Value(i['client_id'] as String?),
      amount: Value(_dn(i['amount'])),
      date: Value(i['date'] as String?),
      paymentMethod: Value(i['payment_method'] as String?),
      notes: Value(i['notes'] as String?),
      recordedBy: Value(i['recorded_by'] as String?),
      updatedAt: Value(_ts(i['updated_at'])),
      // Absent on a server older than 20270104: NULL, an old receipt.
      allocatedToJson:
          Value(i['allocated_to'] == null ? null : jsonEncode(i['allocated_to'])),
      forSaleId: Value(i['for_sale_id'] as String?),
    );

EmployeesCompanion employeeFromServer(Map<String, dynamic> i) => EmployeesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      name: Value(i['name'] as String?),
      role: Value(i['role'] as String?),
      position: Value(i['position'] as String?),
      department: Value(i['department'] as String?),
      status: Value(i['status'] as String?),
      payType: Value(i['pay_type'] as String?),
      salary: Value(_dn(i['salary'])),
      dailyRate: Value(_dn(i['daily_rate'])),
      daysWorked: Value(_dn(i['days_worked'])),
      amountPaid: Value(_dn(i['amount_paid'])),
      phone: Value(i['phone'] as String?),
      email: Value(i['email'] as String?),
      bankAccount: Value(i['bank_account'] as String?),
      employmentType: Value(i['employment_type'] as String?),
      joiningDate: Value(i['joining_date'] as String?),
      notes: Value(i['notes'] as String?),
      userId: Value(i['user_id'] as String?),
      updatedAt: Value(_ts(i['updated_at'])),
    );

InventoryLocationsCompanion inventoryLocationFromServer(Map<String, dynamic> i) =>
    InventoryLocationsCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      name: i['name'] as String,
      type: i['type'] as String,
      referenceId: Value(i['reference_id'] as String?),
      updatedAt: Value(_ts(i['updated_at'])),
    );

InventoryBalancesCompanion inventoryBalanceFromServer(Map<String, dynamic> i) =>
    InventoryBalancesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      productId: i['product_id'] as String,
      locationId: Value(i['location_id'] as String?),
      quantity: Value(_dn(i['quantity'])),
      updatedAt: Value(_ts(i['updated_at'])),
    );

ProductBatchesCompanion productBatchFromServer(Map<String, dynamic> i) =>
    ProductBatchesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      productId: i['product_id'] as String,
      purchaseId: Value(i['purchase_id'] as String?),
      supplierId: Value(i['supplier_id'] as String?),
      warehouseId: Value(i['warehouse_id'] as String?),
      receivedDate: Value(i['received_date'] as String?),
      expiryDate: Value(i['expiry_date'] as String?),
      unitCost: Value(_dn(i['unit_cost'])),
      qtyReceived: Value(_dn(i['qty_received'])),
      qtyRemaining: Value(_dn(i['qty_remaining'])),
      origin: Value(i['origin'] as String?),
      costBasis: Value(i['cost_basis'] as String?),
      note: Value(i['note'] as String?),
      updatedAt: Value(_ts(i['updated_at'])),
    );

VehiclesCompanion vehicleFromServer(Map<String, dynamic> i) => VehiclesCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      name: Value(i['name'] as String?),
      plateNumber: Value(i['plateNumber'] as String?),
      type: Value(i['type'] as String?),
      status: Value(i['status'] as String?),
      capacity: Value(_dn(i['capacity'])),
      fuelType: Value(i['fuelType'] as String?),
      updatedAt: Value(_ts(i['updated_at'])),
    );

RouteStopsCompanion routeStopFromServer(Map<String, dynamic> i) => RouteStopsCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      routeId: i['route_id'] as String,
      invoiceId: Value(i['invoice_id'] as String?),
      clientId: Value(i['client_id'] as String?),
      clientName: Value(i['client_name'] as String?),
      sequence: Value((i['sequence'] as num?)?.toInt()),
      status: Value(i['status'] as String?),
      notes: Value(i['notes'] as String?),
      cashCollected: Value(_dn(i['cash_collected'])),
      itemsDeliveredJson:
          Value(i['items_delivered'] == null ? null : jsonEncode(i['items_delivered'])),
      visitedAt: Value(_ts(i['visited_at'])),
      updatedAt: Value(_ts(i['updated_at'])),
    );

PurchaseReturnsCompanion purchaseReturnFromServer(Map<String, dynamic> i) =>
    PurchaseReturnsCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      purchaseId: Value(i['purchase_id'] as String?),
      supplierId: Value(i['supplier_id'] as String?),
      supplierName: Value(i['supplier_name'] as String?),
      productId: Value(i['product_id'] as String?),
      productName: Value(i['product_name'] as String?),
      quantity: Value(_dn(i['quantity'])),
      unitPrice: Value(_dn(i['unit_price'])),
      totalAmount: Value(_dn(i['total_amount'])),
      reason: Value(i['reason'] as String?),
      date: Value(i['date'] as String?),
      updatedAt: Value(_ts(i['updated_at'])),
    );

UsersLocalCompanion userFromServer(Map<String, dynamic> i) => UsersLocalCompanion.insert(
      id: i['id'] as String,
      tenantId: i['tenant_id'] as String,
      name: Value(i['name'] as String?),
      email: Value(i['email'] as String?),
      status: Value(i['status'] as String?),
      avatarUrl: Value(i['avatar_url'] as String?),
      rolesJson: Value(i['roles'] == null ? null : jsonEncode(i['roles'])),
      permissionsJson: Value(i['permissions'] == null ? null : jsonEncode(i['permissions'])),
      updatedAt: Value(_ts(i['updated_at'])),
    );

// Table getters as top-level functions, so the specs below can be const.
TableInfo _products(AppDatabase db) => db.products;
TableInfo _clients(AppDatabase db) => db.clients;
TableInfo _suppliers(AppDatabase db) => db.suppliers;
TableInfo _invoices(AppDatabase db) => db.invoices;
TableInfo _businessProfile(AppDatabase db) => db.businessProfileLocal;
TableInfo _sales(AppDatabase db) => db.sales;
TableInfo _expenses(AppDatabase db) => db.expenses;
TableInfo _purchases(AppDatabase db) => db.purchases;
TableInfo _dayBook(AppDatabase db) => db.dayBookLocal;
TableInfo _clientPayments(AppDatabase db) => db.clientPayments;
TableInfo _employees(AppDatabase db) => db.employees;
TableInfo _inventoryLocations(AppDatabase db) => db.inventoryLocations;
TableInfo _inventoryBalances(AppDatabase db) => db.inventoryBalances;
TableInfo _productBatches(AppDatabase db) => db.productBatches;
TableInfo _vehicles(AppDatabase db) => db.vehicles;
TableInfo _routeStops(AppDatabase db) => db.routeStops;
TableInfo _purchaseReturns(AppDatabase db) => db.purchaseReturns;
TableInfo _users(AppDatabase db) => db.usersLocal;

const productsMirror = MirrorOps(_products, productFromServer);

/// The 18 tables pullSync used to download in full on every resume. The
/// column lists are what that pull selected, plus updated_at / deleted_at.
/// Capped tables keep the old pull's newest-500; like before, older cached
/// rows are kept, not pruned.
const mirrorSpecs = <DeltaSpec>[
  DeltaSpec.products,
  DeltaSpec('clients', 'id,tenant_id,name,email,phone,address,balance,outstanding_balance,updated_at,deleted_at',
      key: 'm.clients', mirror: MirrorOps(_clients, clientFromServer)),
  DeltaSpec('suppliers', 'id,tenant_id,name,contact_person,phone,balance,updated_at,deleted_at',
      key: 'm.suppliers', mirror: MirrorOps(_suppliers, supplierFromServer)),
  DeltaSpec('invoices',
      'id,tenant_id,invoice_number,client_id,client_name,sale_id,invoice_date,due_date,taxable_amount,'
          'grand_total,paid_amount,payment_status,irn,irn_status,ack_no,signed_qr,items,updated_at,deleted_at',
      key: 'm.invoices', sortCol: 'invoice_date', limit: 500,
      mirror: MirrorOps(_invoices, invoiceFromServer)),
  DeltaSpec('business_profile',
      'id,tenant_id,name,address,phone,email,currency,gst_no,pan_no,upi_id,invoice_terms,updated_at,deleted_at',
      key: 'm.business_profile', hardDelete: true,
      mirror: MirrorOps(_businessProfile, businessProfileFromServer, localKey: 'tenant_id')),
  DeltaSpec('sales',
      'id,tenant_id,shopId,paymentMethod,paymentStatus,subtotal,tax,totalAmount,paidAmount,date,items,'
          'created_at,sold_at,customerInfo,receipt_paid,updated_at,deleted_at',
      key: 'm.sales', sortCol: 'date', limit: 500, mirror: MirrorOps(_sales, saleFromServer)),
  DeltaSpec('expenses', 'id,tenant_id,category,amount,note,date,created_at,updated_at,deleted_at',
      key: 'm.expenses', sortCol: 'date', limit: 500, mirror: MirrorOps(_expenses, expenseFromServer)),
  DeltaSpec('purchases',
      'id,tenant_id,supplier_id,linked_product_id,quantity,total_amount,date,payment_type,created_at,updated_at,deleted_at',
      key: 'm.purchases', sortCol: 'date', limit: 500, mirror: MirrorOps(_purchases, purchaseFromServer)),
  DeltaSpec('day_book',
      'id,tenant_id,date,location_id,opening_balance,closing_balance,total_sales,total_expenses,is_closed,'
          'closed_at,closed_by,physical_cash,variance,updated_at,deleted_at',
      key: 'm.day_book', hardDelete: true, mirror: MirrorOps(_dayBook, dayBookFromServer)),
  DeltaSpec('client_payments',
      'id,tenant_id,client_id,amount,date,payment_method,notes,recorded_by,allocated_to,for_sale_id,'
          'updated_at,deleted_at',
      key: 'm.client_payments', hardDelete: true,
      mirror: MirrorOps(_clientPayments, clientPaymentFromServer)),
  DeltaSpec('employees',
      'id,tenant_id,name,role,position,department,status,pay_type,salary,daily_rate,days_worked,amount_paid,'
          'phone,email,bank_account,employment_type,joining_date,notes,user_id,updated_at,deleted_at',
      key: 'm.employees', mirror: MirrorOps(_employees, employeeFromServer)),
  DeltaSpec('inventory_locations', 'id,tenant_id,name,type,reference_id,updated_at,deleted_at',
      key: 'm.inventory_locations', mirror: MirrorOps(_inventoryLocations, inventoryLocationFromServer)),
  DeltaSpec('inventory_balances', 'id,tenant_id,product_id,location_id,quantity,updated_at,deleted_at',
      key: 'm.inventory_balances', hardDelete: true,
      mirror: MirrorOps(_inventoryBalances, inventoryBalanceFromServer)),
  // Only lots with stock left, as before: a lot that runs out leaves the cache.
  DeltaSpec('product_batches',
      'id,tenant_id,product_id,purchase_id,supplier_id,warehouse_id,received_date,expiry_date,unit_cost,'
          'qty_received,qty_remaining,origin,cost_basis,note,updated_at,deleted_at',
      key: 'm.product_batches', hardDelete: true, liveGt: ('qty_remaining', 0),
      mirror: MirrorOps(_productBatches, productBatchFromServer)),
  DeltaSpec('vehicles', 'id,tenant_id,name,plateNumber,type,status,capacity,fuelType,updated_at,deleted_at',
      key: 'm.vehicles', mirror: MirrorOps(_vehicles, vehicleFromServer)),
  DeltaSpec('route_stops',
      'id,tenant_id,route_id,invoice_id,client_id,client_name,sequence,status,notes,cash_collected,'
          'items_delivered,visited_at,updated_at,deleted_at',
      key: 'm.route_stops', hardDelete: true, mirror: MirrorOps(_routeStops, routeStopFromServer)),
  DeltaSpec('purchase_returns',
      'id,tenant_id,purchase_id,supplier_id,supplier_name,product_id,product_name,quantity,unit_price,'
          'total_amount,reason,date,updated_at,deleted_at',
      key: 'm.purchase_returns', hardDelete: true,
      mirror: MirrorOps(_purchaseReturns, purchaseReturnFromServer)),
  DeltaSpec('users', 'id,tenant_id,name,email,status,avatar_url,roles,permissions,updated_at,deleted_at',
      key: 'm.users', hardDelete: true, mirror: MirrorOps(_users, userFromServer)),
];
