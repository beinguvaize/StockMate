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
  final bool? showGstin;
  final bool? showCustomerGstin;
  final bool? showTaxBreakdown;
  final bool? showAddress;
  final bool? showPhone;
  final bool? showCustomerName;
  final bool? showUpi;
  final bool? showDiscount;
  final String? billTitle;
  final String? taxMode;

  /// The shop's state (decides CGST+SGST versus IGST) and its GST code.
  final String? state;
  final String? stateCode;

  /// Address parts (20261206). [hasAddressParts] is whether this server's row
  /// carries the columns at all; false on a server without them.
  final bool hasAddressParts;
  final String? addressLine1;
  final String? addressArea;
  final String? addressLandmark;
  final String? addressCity;
  final String? addressPin;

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
    this.showGstin,
    this.showCustomerGstin,
    this.showTaxBreakdown,
    this.showAddress,
    this.showPhone,
    this.showCustomerName,
    this.showUpi,
    this.showDiscount,
    this.billTitle,
    this.taxMode,
    this.state,
    this.stateCode,
    this.hasAddressParts = false,
    this.addressLine1,
    this.addressArea,
    this.addressLandmark,
    this.addressCity,
    this.addressPin,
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
      showGstin: json['show_gstin'] as bool?,
      showCustomerGstin: json['show_customer_gstin'] as bool?,
      showTaxBreakdown: json['show_tax_breakdown'] as bool?,
      showAddress: json['show_address'] as bool?,
      showPhone: json['show_phone'] as bool?,
      showCustomerName: json['show_customer_name'] as bool?,
      showUpi: json['show_upi'] as bool?,
      showDiscount: json['show_discount'] as bool?,
      billTitle: json['bill_title'] as String?,
      taxMode: json['tax_mode'] as String?,
      state: json['state'] as String?,
      stateCode: json['state_code'] as String?,
      hasAddressParts: json.containsKey('address_line1'),
      addressLine1: json['address_line1'] as String?,
      addressArea: json['address_area'] as String?,
      addressLandmark: json['address_landmark'] as String?,
      addressCity: json['address_city'] as String?,
      addressPin: json['address_pin'] as String?,
    );
  }
}
