/// GST on purchase bills, for the phone.
/// ==========================================================================
///
/// The figures here are for showing the person what the bill says, so they
/// can check it against the paper bill, and for filling the tax fields that
/// process_purchase / edit_purchase_bill already accept. The server checks
/// every figure again and decides stock cost and the ledger; nothing here
/// posts money.
///
/// The line split is the same rule as src/lib/purchaseLineTax.js on the web.
/// Both are held to shared/fixtures/purchase_line_tax.json: add a case there,
/// not in either test file.
library;

import 'package:mobile_app/core/utils/gst_states.dart';

// ── GSTIN ────────────────────────────────────────────────────────────────────

final RegExp _gstinRe =
    RegExp(r'^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$');

String cleanGstin(String? g) =>
    (g ?? '').trim().toUpperCase().replaceAll(RegExp(r'\s'), '');

bool isValidGstin(String? g) => _gstinRe.hasMatch(cleanGstin(g));

/// Why a typed GSTIN is not in the right shape, or null when it is (or is
/// blank, which is allowed). The format only: the server is the final check.
String? gstinProblem(String? raw) {
  final g = cleanGstin(raw);
  if (g.isEmpty) return null;
  if (g.length != 15) {
    return 'A GSTIN has 15 letters and numbers. This one has ${g.length}.';
  }
  if (!_gstinRe.hasMatch(g)) {
    return 'This does not look like a GSTIN. Check it against the bill.';
  }
  if (gstStateName(g.substring(0, 2)).isEmpty) {
    return 'The first two digits are not a state code. Check it against the bill.';
  }
  return null;
}

// ── The shop ─────────────────────────────────────────────────────────────────

enum GstRegistration { regular, composition, unregistered }

double r2(num n) => (n * 100).round() / 100;

/// Set, to where the row came from, on a shop profile whose
/// gst_registration_type is still being read.
const kRegistrationPending = '_registration_pending';

enum ProfileSource { phone, server }

/// Whether [p] can say how the shop is registered. While the type is being read
/// it can only when it carries the one read before.
bool registrationKnown(Map<String, dynamic> p) =>
    p[kRegistrationPending] == null || p.containsKey('gst_registration_type');

/// What the shop's profile says about GST on its purchases.
class PurchaseGstShop {
  /// business_profile.tax_mode: EXCLUSIVE, INCLUSIVE or NONE.
  final String taxMode;
  final GstRegistration registration;

  /// Two-digit state code of the shop, '' when not known.
  final String homeState;

  const PurchaseGstShop({
    this.taxMode = 'EXCLUSIVE',
    this.registration = GstRegistration.unregistered,
    this.homeState = '',
  });

  /// Same rule as resolveRegistrationType on the web: an explicit
  /// gst_registration_type wins; else NONE or no GSTIN is unregistered.
  factory PurchaseGstShop.fromProfile(Map<String, dynamic>? p) {
    // Until its registration type is read a shop is asked for no GST, as with
    // no profile at all.
    final b = p == null || !registrationKnown(p)
        ? const <String, dynamic>{}
        : p;
    final mode = (b['tax_mode'] ?? 'EXCLUSIVE').toString().trim().toUpperCase();
    final gstNo = cleanGstin((b['gst_no'] ?? b['gstin'])?.toString());
    final explicit =
        (b['gst_registration_type'] ?? '').toString().trim().toUpperCase();
    final reg = switch (explicit) {
      'REGULAR' => GstRegistration.regular,
      'COMPOSITION' => GstRegistration.composition,
      'UNREGISTERED' => GstRegistration.unregistered,
      _ => (mode == 'NONE' || gstNo.isEmpty)
          ? GstRegistration.unregistered
          : GstRegistration.regular,
    };
    final sc = (b['state_code'] ?? '').toString().trim();
    final home = RegExp(r'^\d{2}$').hasMatch(sc)
        ? sc
        : RegExp(r'^\d{2}').hasMatch(gstNo)
            ? gstNo.substring(0, 2)
            : gstStateCode(b['state']?.toString());
    return PurchaseGstShop(
        taxMode: mode.isEmpty ? 'EXCLUSIVE' : mode,
        registration: reg,
        homeState: home);
  }

  /// Purchase bills ask for GST only on regular GST. A composition shop
  /// cannot claim credit, so it sees the bill as a no-GST shop does.
  bool get asksGst => registration == GstRegistration.regular;

  /// "Prices on the bill are" starts here for every new bill.
  bool get pricesIncludeGstByDefault => taxMode != 'EXCLUSIVE';
}

// ── One line ────────────────────────────────────────────────────────────────

/// A rate the line carries, or null. 0 is a real rate; blank is not.
double? lineRate(Object? raw) {
  if (raw == null) return null;
  if (raw is String && raw.trim().isEmpty) return null;
  final n = raw is num ? raw.toDouble() : double.tryParse(raw.toString());
  if (n == null || !n.isFinite || n < 0 || n > 100) return null;
  return n;
}

/// A product's GST rate for prefilling: only `taxRate`, the column a sale
/// snapshots. `tax_rate` defaults to 18 in the database, so reading it would
/// prefill a rate nobody chose.
double? productRate(Map<String, dynamic>? product) =>
    lineRate(product?['taxRate']);

class PurchaseLineTax {
  final bool recorded;
  final bool inclusive;
  final bool interstate;
  final double? taxRate;
  final double taxable;
  final double cgst;
  final double sgst;
  final double igst;
  final double tax;

  /// The line on the paper bill, GST included.
  final double billTotal;
  final bool itcEligible;

  /// What the server costs this line's stock on (purchase_line_stock_amount,
  /// 20270163), before any round-off. ONE rule: before GST exactly when the
  /// GST is claimed back (itcEligible), else the whole amount paid. Shown
  /// only; the phone sends no cost.
  final double stockAmount;
  final String? supplierGstin;
  final String? placeOfSupply;

  const PurchaseLineTax({
    required this.recorded,
    required this.inclusive,
    required this.interstate,
    required this.taxRate,
    required this.taxable,
    required this.cgst,
    required this.sgst,
    required this.igst,
    required this.tax,
    required this.billTotal,
    required this.itcEligible,
    required this.stockAmount,
    required this.supplierGstin,
    required this.placeOfSupply,
  });
}

/// The GST on one purchase line. [amount] is what the person typed for the
/// line; [inclusive] is the bill's "Prices on the bill are With GST".
PurchaseLineTax computePurchaseLineTax({
  required double amount,
  required double? rate,
  required bool inclusive,
  required PurchaseGstShop shop,
  String? supplierGstin,
}) {
  final amt = amount.isFinite ? amount : 0.0;
  final taxRate = lineRate(rate);
  final gstin = cleanGstin(supplierGstin);
  final registered = isValidGstin(gstin);
  final home = shop.homeState;
  final supplierState = registered ? gstin.substring(0, 2) : '';
  final interstate =
      home.isNotEmpty && supplierState.isNotEmpty && home != supplierState;
  final itc = shop.registration == GstRegistration.regular && registered;
  final g = registered ? gstin : null;
  final pos = home.isEmpty ? null : home;

  if (taxRate == null) {
    return PurchaseLineTax(
        recorded: false, inclusive: inclusive, interstate: interstate,
        taxRate: null, taxable: r2(amt), cgst: 0, sgst: 0, igst: 0, tax: 0,
        billTotal: r2(amt), itcEligible: false, stockAmount: r2(amt),
        supplierGstin: g,
        placeOfSupply: pos);
  }

  final divisor = 1 + taxRate / 100;
  final rawTaxable = inclusive ? amt / divisor : amt;
  final rawTax = rawTaxable * taxRate / 100;
  double cgst, sgst, igst;
  if (interstate) {
    cgst = 0;
    sgst = 0;
    igst = r2(rawTax);
  } else {
    // An odd paisa goes to SGST rather than vanishing.
    final whole = r2(rawTax);
    cgst = r2(whole / 2);
    sgst = r2(whole - cgst);
    igst = 0;
  }
  final tax = r2(cgst + sgst + igst);
  // Inclusive: rounding is absorbed by taxable, so the parts add back to
  // exactly what was typed.
  final taxable = inclusive ? r2(amt - tax) : r2(rawTaxable);
  final billTotal = inclusive ? r2(amt) : r2(taxable + tax);
  return PurchaseLineTax(
      recorded: true, inclusive: inclusive, interstate: interstate,
      taxRate: taxRate, taxable: taxable, cgst: cgst, sgst: sgst, igst: igst,
      tax: tax, billTotal: billTotal, itcEligible: itc,
      stockAmount: itc && billTotal > 0 ? r2(billTotal - tax) : billTotal,
      supplierGstin: g, placeOfSupply: pos);
}

// ── The bill ────────────────────────────────────────────────────────────────

class BillGstTotals {
  final double taxable;
  final double cgst;
  final double sgst;
  final double igst;
  final double tax;
  final double billTotal;

  /// GST on lines that can claim credit.
  final double itc;

  /// Lines with no rate.
  final int notRecorded;
  final bool interstate;

  const BillGstTotals({
    this.taxable = 0,
    this.cgst = 0,
    this.sgst = 0,
    this.igst = 0,
    this.tax = 0,
    this.billTotal = 0,
    this.itc = 0,
    this.notRecorded = 0,
    this.interstate = false,
  });

  factory BillGstTotals.of(Iterable<PurchaseLineTax> lines) {
    double t = 0, c = 0, s = 0, i = 0, b = 0, itc = 0;
    var nr = 0;
    var inter = false;
    for (final l in lines) {
      t += l.taxable;
      c += l.cgst;
      s += l.sgst;
      i += l.igst;
      b += l.billTotal;
      if (l.itcEligible) itc += l.tax;
      if (!l.recorded) nr++;
      if (l.interstate) inter = true;
    }
    return BillGstTotals(
        taxable: r2(t), cgst: r2(c), sgst: r2(s), igst: r2(i),
        tax: r2(c + s + i), billTotal: r2(b), itc: r2(itc),
        notRecorded: nr, interstate: inter);
  }
}

// ── A saved line ────────────────────────────────────────────────────────────

/// True when a saved purchase row carries GST (a rate or a split), the same
/// test get_gstr3b_inward uses for "not recorded".
bool rowHasGst(Map<String, dynamic> row) =>
    row['tax_rate'] != null ||
    row['cgst_amount'] != null ||
    row['sgst_amount'] != null ||
    row['igst_amount'] != null;

// ── What is sent ────────────────────────────────────────────────────────────

/// How p_total_amount relates to the GST.
enum PurchaseTotalRule {
  /// The line total on the paper bill, GST included.
  lineTotalWithGst,

  /// The amount as the person typed it (before GST on a "Before GST" bill).
  amountAsTyped,
}

/// The one place that decides what a purchase line sends.
const PurchaseTotalRule kPurchaseTotalRule = PurchaseTotalRule.lineTotalWithGst;

class PurchaseGstPayload {
  PurchaseGstPayload._();

  /// The owner's decision: the line amount is the with-GST total for both
  /// price choices. The server derives stock cost from it: before GST if and
  /// only if the line's GST is claimed back to 1250 (a REGULAR shop and a
  /// supplier with a GSTIN), else the full amount paid; the phone sends no
  /// cost. null would send exactly
  /// what the phone sent before GST existed here, with the fields hidden.
  static PurchaseTotalRule? decision = kPurchaseTotalRule;

  /// Does the server cost a with-GST line total before GST (20270163)? Read
  /// from a probe of purchases.prices_include_gst, as the web does; null
  /// until known. Until a definite yes the phone sends today's call: an
  /// older server would cost stock at the with-GST total.
  static bool? serverReady;

  static bool get on => decision != null && serverReady == true;

  static bool _sendsNew(PurchaseTotalRule? r, bool? server) =>
      r != null && (server ?? serverReady) == true;

  static double _total(double typed, PurchaseLineTax? t, PurchaseTotalRule r) =>
      t != null && t.recorded && r == PurchaseTotalRule.lineTotalWithGst
          ? t.billTotal
          : r2(typed);

  static Map<String, dynamic> _taxKeys(PurchaseLineTax t, String p) => {
        '${p}taxable_amount': t.taxable,
        '${p}tax_rate': t.taxRate,
        '${p}cgst_amount': t.cgst,
        '${p}sgst_amount': t.sgst,
        '${p}igst_amount': t.igst,
        '${p}itc_eligible': t.itcEligible,
        '${p}supplier_gstin': t.supplierGstin,
        '${p}place_of_supply': t.placeOfSupply,
      };

  /// p_total_amount and the GST parameters of one process_purchase call.
  /// [tax] is null for a shop not asked for GST; for a GST bill every line
  /// has one (not recorded when it has no rate) and sends the price choice.
  /// [roundOff] goes on one line of the bill only, inside its total.
  static Map<String, dynamic> processPurchaseMoney({
    required double typedAmount,
    PurchaseLineTax? tax,
    double roundOff = 0,
    PurchaseTotalRule? rule,
    bool? server,
  }) {
    final r = rule ?? decision;
    if (!_sendsNew(r, server)) return {'p_total_amount': typedAmount};
    final ro = r2(roundOff);
    final out = <String, dynamic>{
      'p_total_amount': r2(_total(typedAmount, tax, r!) + ro),
    };
    if (tax != null && tax.recorded) out.addAll(_taxKeys(tax, 'p_'));
    if (tax != null) out['p_prices_include_gst'] = tax.inclusive;
    if (ro != 0) out['p_round_off'] = ro;
    return out;
  }

  /// total_amount and the GST keys of one edit_purchase_bill line.
  /// [typedAmount] is the saved line total, round-off included; [tax] is
  /// worked out on the total less [savedRoundOff]. A line that already has
  /// GST, or has no rate, is sent as saved and keeps its tax, its price
  /// choice and its round-off (the server keeps what is not sent).
  static Map<String, dynamic> editLineMoney({
    required double typedAmount,
    PurchaseLineTax? tax,
    double savedRoundOff = 0,
    bool alreadyHasGst = false,
    PurchaseTotalRule? rule,
    bool? server,
  }) {
    final r = rule ?? decision;
    if (!_sendsNew(r, server) || alreadyHasGst || tax == null || !tax.recorded) {
      return {'total_amount': typedAmount};
    }
    return {
      'total_amount':
          r2(_total(typedAmount - savedRoundOff, tax, r!) + savedRoundOff),
      ..._taxKeys(tax, ''),
      'prices_include_gst': tax.inclusive,
    };
  }
}

/// The probe's answer: true when purchases.prices_include_gst could be read,
/// false when the column is missing, null when it cannot be told (offline,
/// timeout, server error). Same rule as serverHasBillGst on the web.
bool? serverHasBillGst({required bool errored, String? code, String? message}) {
  if (!errored) return true;
  final c = code ?? '';
  final m = message ?? '';
  if (c == '42703' || c == 'PGRST204' ||
      RegExp(r'prices_include_gst.* does not exist', caseSensitive: false).hasMatch(m)) {
    return false;
  }
  return null;
}

/// The bill's round-off: the printed total less the lines, when it is a
/// round-off (a paisa to Rs 1 either way). Anything else is not sent.
const double kRoundOffLimit = 1.0;
double billRoundOff({double? printedTotal, required double linesTotal}) {
  if (printedTotal == null || !printedTotal.isFinite) return 0;
  final ro = r2(printedTotal - linesTotal);
  if (ro.abs() < 0.01 || ro.abs() > kRoundOffLimit + 1e-9) return 0;
  return ro;
}

/// Which line carries the round-off: the last one with an amount, as on
/// the web. -1 when none has one.
int roundOffCarrier(List<double> amounts) {
  var k = -1;
  for (var i = 0; i < amounts.length; i++) {
    if (amounts[i] > 0) k = i;
  }
  return k;
}

/// A plain heading for the purchase-bill refusals of 20270163.
typedef PurchaseGstRefusal = ({String title, String whatToDo});

PurchaseGstRefusal? purchaseGstRefusal(String? raw) {
  final s = raw ?? '';
  if (s.contains('PURCHASE_ROUND_OFF_TOO_BIG')) {
    return (
      title: 'Round-off is more than ₹1',
      whatToDo: 'A bill can be rounded off by at most ₹1 either way. Check the '
          'line amounts against the paper bill, then try again.',
    );
  }
  if (s.contains('PURCHASE_TOTAL_MISMATCH')) {
    return (
      title: 'Line total does not match its GST',
      whatToDo: 'A line\'s amount and its GST do not add up. Check the rate and '
          'the amount against the paper bill, then try again.',
    );
  }
  if (s.contains('PURCHASE_EDIT_NEEDS_UPDATE')) {
    return (
      title: 'Update the app to edit this bill',
      whatToDo: 'This bill was saved by a newer version of the app. Update the '
          'app, then edit it.',
    );
  }
  return null;
}
