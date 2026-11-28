import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, SupabaseClient;

import 'package:mobile_app/features/hr/data/staff_advances.dart'
    show isGatewayCode;
import 'package:mobile_app/features/settings/data/models/business_profile.dart';

/// The shop's address as parts (approved phone address-01 to 06).
///
/// Since 20261206 the server keeps five parts beside the one printed line
/// (`business_profile.address_line1`, `_area`, `_landmark`, `_city`, `_pin`)
/// and derives that line from them. A server without the columns (production
/// today) keeps the single field, and so does this app there: detected from
/// the profile row itself, which carries the columns only where they exist.
///
/// State is not a part: it is the shop's existing `business_profile.state` /
/// `state_code`, which first-time setup asks for and which decides CGST+SGST
/// versus IGST.

class AddressParts {
  final String line1, area, landmark, city, pin;
  const AddressParts({
    this.line1 = '',
    this.area = '',
    this.landmark = '',
    this.city = '',
    this.pin = '',
  });

  AddressParts copyWith(
          {String? line1,
          String? area,
          String? landmark,
          String? city,
          String? pin}) =>
      AddressParts(
        line1: line1 ?? this.line1,
        area: area ?? this.area,
        landmark: landmark ?? this.landmark,
        city: city ?? this.city,
        pin: pin ?? this.pin,
      );

  /// Tidy, as the server stores them.
  AddressParts get tidied => AddressParts(
        line1: tidyPart(line1),
        area: tidyPart(area),
        landmark: tidyPart(landmark),
        city: tidyPart(city),
        pin: pin.replaceAll(RegExp(r'\s'), ''),
      );

  @override
  bool operator ==(Object other) =>
      other is AddressParts &&
      other.line1 == line1 &&
      other.area == area &&
      other.landmark == landmark &&
      other.city == city &&
      other.pin == pin;

  @override
  int get hashCode => Object.hash(line1, area, landmark, city, pin);
}

/// One line, no doubled commas. Same rule as the web's joinAddress and the
/// server's shop_address_tidy: runs of spaces and newlines become one space,
/// commas or spaces at either end are dropped.
String tidyPart(String? s) => (s ?? '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim()
    .replaceAll(RegExp(r'^[,\s]+|[,\s]+$'), '');

/// The printed line, in the order the server derives it:
/// "14, 2nd Cross, Jayanagar, Near the bus stop, Bengaluru - 560041".
String joinAddress(AddressParts a) {
  final tail = [tidyPart(a.city), a.pin.trim()]
      .where((s) => s.isNotEmpty)
      .join(' - ');
  return [tidyPart(a.line1), tidyPart(a.area), tidyPart(a.landmark), tail]
      .where((s) => s.isNotEmpty)
      .join(', ');
}

bool _anyPart(BusinessProfile p) => [
      p.addressLine1,
      p.addressArea,
      p.addressLandmark,
      p.addressCity,
      p.addressPin
    ].any((s) => (s ?? '').trim().isNotEmpty);

/// A shop with an address line and no parts: made before parts were kept, or
/// last changed by an older app (which clears them).
bool isOlderShopAddress(BusinessProfile p) =>
    p.hasAddressParts && !_anyPart(p) && (p.address ?? '').trim().isNotEmpty;

/// The edit form's starting parts. An older shop's line goes, unchanged, into
/// the street line; nothing is split or guessed from it.
AddressParts addressFormFrom(BusinessProfile p) => _anyPart(p)
    ? AddressParts(
        line1: p.addressLine1 ?? '',
        area: p.addressArea ?? '',
        landmark: p.addressLandmark ?? '',
        city: p.addressCity ?? '',
        pin: p.addressPin ?? '',
      )
    : AddressParts(line1: p.address ?? '');

/// The read view: three lines as the bill prints them (street and area, the
/// landmark, then city, PIN and state). Null when there are no parts.
({String first, String landmark, String last})? addressReadLines(
    BusinessProfile p) {
  if (!_anyPart(p)) return null;
  final a = addressFormFrom(p);
  final first =
      [tidyPart(a.line1), tidyPart(a.area)].where((s) => s.isNotEmpty).join(', ');
  final cityPin =
      [tidyPart(a.city), a.pin.trim()].where((s) => s.isNotEmpty).join(' ');
  final last = [cityPin, (p.state ?? '').trim()]
      .where((s) => s.isNotEmpty)
      .join(', ');
  return (first: first, landmark: tidyPart(a.landmark), last: last);
}

/// What is wrong with each field, in the words drawn for the phone
/// (address-04). Empty means it may be saved. Same rules as setup and the
/// server: street, area, city and a 6-digit PIN required; landmark optional.
Map<String, String> addressErrors(AddressParts a, String? state) {
  final e = <String, String>{};
  if (tidyPart(a.line1).isEmpty) {
    e['line1'] = 'Enter the building or shop number and street.';
  }
  if (tidyPart(a.area).isEmpty) e['area'] = 'Enter the area or locality.';
  if (tidyPart(a.city).isEmpty) e['city'] = 'Add the city.';
  final pin = a.pin.trim();
  if (pin.isEmpty) {
    e['pin'] = 'Enter the 6-digit PIN code.';
  } else if (!RegExp(r'^\d+$').hasMatch(pin)) {
    e['pin'] = 'Numbers only.';
  } else if (pin.length != 6) {
    e['pin'] = 'Must be 6 digits. This has ${pin.length}.';
  }
  if ((state ?? '').trim().isEmpty) e['state'] = 'Choose the state.';
  if (e.isEmpty && joinAddress(a).length > 500) {
    e['line1'] = 'Too long to print. Keep the address under 500 characters.';
  }
  return e;
}

/// "Fix the 2 marked fields to save."
String fixFieldsText(int n) =>
    'Fix the ${n == 1 ? 'marked field' : '$n marked fields'} to save.';

/// A failed write, sorted for the screen. `refused`: the database answered
/// with a reason, so nothing was saved; say the reason. Otherwise the reply
/// was lost and the change may have gone through: never "not saved".
({bool refused, String reason}) addressWriteOutcome(Object e) {
  if (e is PostgrestException && !isGatewayCode(e.code)) {
    return (refused: true, reason: e.message);
  }
  if (e is PostgrestException) {
    return (
      refused: false,
      reason: 'The server answered ${e.code ?? ''} ${e.message}'.trim(),
    );
  }
  if (e is TimeoutException) {
    return (refused: false, reason: 'The server took too long to answer.');
  }
  return (refused: false, reason: '$e');
}

/// The GST state list (first two digits of a GSTIN). Same as the web's
/// src/lib/gstStates.js INDIAN_STATES; retired codes 25 and 28 left out.
const kGstStates = <(String, String)>[
  ('Jammu & Kashmir', '01'), ('Himachal Pradesh', '02'), ('Punjab', '03'),
  ('Chandigarh', '04'), ('Uttarakhand', '05'), ('Haryana', '06'),
  ('Delhi', '07'), ('Rajasthan', '08'), ('Uttar Pradesh', '09'),
  ('Bihar', '10'), ('Sikkim', '11'), ('Arunachal Pradesh', '12'),
  ('Nagaland', '13'), ('Manipur', '14'), ('Mizoram', '15'),
  ('Tripura', '16'), ('Meghalaya', '17'), ('Assam', '18'),
  ('West Bengal', '19'), ('Jharkhand', '20'), ('Odisha', '21'),
  ('Chhattisgarh', '22'), ('Madhya Pradesh', '23'), ('Gujarat', '24'),
  ('Dadra & Nagar Haveli and Daman & Diu', '26'), ('Maharashtra', '27'),
  ('Karnataka', '29'), ('Goa', '30'), ('Lakshadweep', '31'),
  ('Kerala', '32'), ('Tamil Nadu', '33'), ('Puducherry', '34'),
  ('Andaman & Nicobar Islands', '35'), ('Telangana', '36'),
  ('Andhra Pradesh', '37'), ('Ladakh', '38'), ('Other Territory', '97'),
];

String? stateCodeFor(String? name) {
  final n = (name ?? '').trim().toLowerCase().replaceAll('&', 'and');
  for (final s in kGstStates) {
    if (s.$1.toLowerCase().replaceAll('&', 'and') == n) return s.$2;
  }
  return null;
}

// ── Saving ──────────────────────────────────────────────────────────────────

/// The writes the Edit business screen makes. Online only, as the profile
/// edit always was: there is no offline queue for business details, and no
/// money moves.
abstract class BusinessSaver {
  /// set_shop_address: the parts and the state. Throws on refusal.
  Future<void> saveAddress(AddressParts parts, String state);

  /// The other fields (name, GSTIN, phone, email, currency, and `address` on
  /// a server without parts). Throws when the server refuses or saves
  /// nothing.
  Future<void> saveDetails(String tenantId, Map<String, dynamic> updates);

  /// Read the row back after a reply was lost.
  Future<Map<String, dynamic>?> reread(String tenantId);
}

class SupabaseBusinessSaver implements BusinessSaver {
  final SupabaseClient client;
  const SupabaseBusinessSaver(this.client);

  @override
  Future<void> saveAddress(AddressParts parts, String state) async {
    final p = parts.tidied;
    await client.rpc('set_shop_address', params: {
      'p_line1': p.line1,
      'p_area': p.area,
      'p_landmark': p.landmark,
      'p_city': p.city,
      'p_pin': p.pin,
      'p_state': state.trim(),
      'p_state_code': stateCodeFor(state),
    }).timeout(const Duration(seconds: 20));
  }

  @override
  Future<void> saveDetails(String tenantId, Map<String, dynamic> updates) async {
    final rows = await client
        .from('business_profile')
        .update(updates)
        .eq('tenant_id', tenantId)
        .select('tenant_id')
        .timeout(const Duration(seconds: 20));
    // A refused UPDATE through the row policy is silent: zero rows.
    if ((rows as List).isEmpty) {
      throw const PostgrestException(
          message:
              'The server saved nothing: only the shop owner can change business details.',
          code: '42501');
    }
  }

  @override
  Future<Map<String, dynamic>?> reread(String tenantId) async =>
      await client
          .from('business_profile')
          .select()
          .eq('tenant_id', tenantId)
          .maybeSingle()
          .timeout(const Duration(seconds: 20));
}

/// After a lost reply: does the server hold what was sent?
bool rowHolds(Map<String, dynamic>? row, AddressParts sent, String state) {
  if (row == null) return false;
  final p = sent.tidied;
  String? n(String s) => s.isEmpty ? null : s;
  return row['address_line1'] == n(p.line1) &&
      row['address_area'] == n(p.area) &&
      row['address_landmark'] == n(p.landmark) &&
      row['address_city'] == n(p.city) &&
      row['address_pin'] == n(p.pin) &&
      (row['state'] ?? '') == state.trim();
}
