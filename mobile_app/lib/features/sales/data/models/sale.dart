/// sales.delivery_method, as the web reads it.
bool isDeliveryBill(Object? method) => '${method ?? ''}'.toUpperCase() == 'DELIVERY';

class Sale {
  final String id;
  final String? shopId;
  final String? customerName;           // top-level field in DB
  final Map<String, dynamic>? customerInfo;
  final String? paymentMethod;
  final String? paymentStatus;
  final String? routeId;
  final List<dynamic>? items;
  final double? subtotal;
  final double? discount;
  /// Made by the GST-after-the-order-discount rule (20270170 / 20270171).
  /// Null when the row does not say (the phone's saved copy does not keep it).
  final bool? gstAfterDiscount;
  /// A delivery bill: its fee is inside totalAmount and kept nowhere else.
  final bool isDelivery;
  final double? tax;
  final double? totalAmount;
  final double? paidAmount;
  /// Actual cash handed over. May exceed the bill (change given, or the
  /// excess applied to older dues); paidAmount is capped at the bill.
  final double? amountReceived;
  /// The part of [paidAmount] that client receipts put on this bill (server
  /// 20270104, sales.receipt_paid). That money is posted, and shown, by its
  /// receipt; the rest of paidAmount is the bill's own. 0 on an older server.
  final double receiptPaid;
  final String? date;
  final String? status;
  /// sales.voided_at, set when the bill was voided. Null on a live bill.
  final String? voidedAt;
  final DateTime? createdAt;
  final String? invoiceId; // back-link if this sale has been converted to a GST invoice
  /// sales.fulfillment_status: 'FULFILLED' (a counter bill), or for a
  /// Delivery bill made on the web 'PENDING_DISPATCH' until it is dispatched,
  /// then 'DISPATCHED'. Read from the server row (every sales read is
  /// `select *`); null when the row does not carry it (the phone's old offline
  /// table, a sale still queued on this phone).
  final String? fulfillmentStatus;
  /// Null for a sale the server has. 'pending' = rung on this phone and still
  /// queued; 'refused' = the server said no on replay (NOT in the books).
  final String? syncState;

  Sale({
    required this.id,
    this.shopId,
    this.customerName,
    this.customerInfo,
    this.paymentMethod,
    this.paymentStatus,
    this.routeId,
    this.items,
    this.subtotal,
    this.discount,
    this.gstAfterDiscount,
    this.isDelivery = false,
    this.tax,
    this.totalAmount,
    this.paidAmount,
    this.amountReceived,
    this.receiptPaid = 0,
    this.date,
    this.status,
    this.voidedAt,
    this.createdAt,
    this.invoiceId,
    this.fulfillmentStatus,
    this.syncState,
  });

  /// A voided bill: any one of the three says so. A void that lands before a
  /// late write can leave paymentStatus PENDING, and is a void all the same.
  bool get isVoided =>
      (voidedAt ?? '').isNotEmpty ||
      (status ?? '').toUpperCase() == 'VOIDED' ||
      (paymentStatus ?? '').toUpperCase() == 'VOIDED';

  bool get isUnsynced => syncState == 'pending' || syncState == 'refused';

  /// Resolved display name — checks customerName, then customerInfo.name, then fallback.
  String get displayCustomerName =>
      customerName?.isNotEmpty == true
          ? customerName!
          : (customerInfo?['name'] as String?)?.isNotEmpty == true
              ? customerInfo!['name'] as String
              : 'Walk-in Customer';

  /// The till sends PAID with the amount it took, and the server works the
  /// status out from that amount (process_sale). A bill still on this phone is
  /// read by the same rule, or a part-paid one shows as paid until it is sent.
  static String? _statusShown(Map<String, dynamic> json) {
    final status = json['paymentStatus'] as String?;
    if (status != 'PAID' || !const ['pending', 'synced'].contains(json['_sync'])) return status;
    int paise(Object? v) => (((v as num?) ?? 0) * 100).round();
    final paid = paise(json['paidAmount']);
    if (paid >= paise(json['totalAmount'])) return status;
    return paid > 0 ? 'PARTIAL' : 'UNPAID';
  }

  factory Sale.fromJson(Map<String, dynamic> json) {
    return Sale(
      id: json['id'] as String,
      shopId: json['shopId'] as String?,
      customerName: json['customerName'] as String?,
      customerInfo: json['customerInfo'] as Map<String, dynamic>?,
      paymentMethod: json['paymentMethod'] as String?,
      paymentStatus: _statusShown(json),
      routeId: json['routeId'] as String?,
      items: json['items'] as List<dynamic>?,
      subtotal: (json['subtotal'] as num?)?.toDouble(),
      discount: (json['discount'] as num?)?.toDouble(),
      gstAfterDiscount: json.containsKey('gst_after_discount') ? json['gst_after_discount'] == true : null,
      isDelivery: isDeliveryBill(json['delivery_method']),
      tax: (json['tax'] as num?)?.toDouble(),
      totalAmount: (json['totalAmount'] as num?)?.toDouble(),
      paidAmount: (json['paidAmount'] as num?)?.toDouble(),
      amountReceived: (json['amount_received'] as num?)?.toDouble(),
      receiptPaid: (json['receipt_paid'] as num?)?.toDouble() ?? 0,
      date: json['date'] as String?,
      status: json['status'] as String?,
      voidedAt: json['voided_at'] as String?,
      // The time shown for a sale: when it was billed (sold_at) if the phone
      // sent it, else when it reached the server. A sale billed offline
      // otherwise shows the next morning's upload time.
      createdAt: DateTime.tryParse(
          '${json['sold_at'] ?? json['created_at'] ?? ''}'),
      invoiceId: json['invoice_id'] as String?,
      fulfillmentStatus: json['fulfillment_status'] as String?,
      syncState: json['_sync'] == 'synced' ? null : json['_sync'] as String?,
    );
  }
}
