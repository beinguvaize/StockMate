import 'package:mobile_app/core/print/bill_settings.dart';

class BusinessProfile {
  final String id; // maps to tenant_id (PK)
  final String? name;
  final String? address;
  final String? phone;
  final String? email;
  final String? currency;
  final String? gstNo;
  final String? panNo;
  final String? upiId;
  final String? logoUrl;
  final String? invoiceTerms;
  final String? footerMessage;
  final String? taxMode;

  /// What the receipt shows (business_profile.bill_settings).
  final BillSettings billSettings;

  BusinessProfile({
    required this.id,
    this.name,
    this.address,
    this.phone,
    this.email,
    this.currency,
    this.gstNo,
    this.panNo,
    this.upiId,
    this.logoUrl,
    this.invoiceTerms,
    this.footerMessage,
    this.taxMode,
    this.billSettings = const BillSettings(),
  });

  factory BusinessProfile.fromJson(Map<String, dynamic> json) {
    return BusinessProfile(
      id: (json['tenant_id'] ?? json['id'] ?? '') as String,
      name: json['name'] as String?,
      address: json['address'] as String?,
      phone: json['phone'] as String?,
      email: json['email'] as String?,
      currency: json['currency'] as String?,
      gstNo: json['gst_no'] as String?,
      panNo: json['pan_no'] as String?,
      upiId: json['upi_id'] as String?,
      logoUrl: json['logo_url'] as String?,
      invoiceTerms: json['invoice_terms'] as String?,
      footerMessage: json['footer_message'] as String?,
      taxMode: json['tax_mode'] as String?,
      billSettings: BillSettings.fromJson(json['bill_settings']),
    );
  }
}
