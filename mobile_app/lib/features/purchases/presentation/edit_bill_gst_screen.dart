// Board pgst-11: add GST to a saved bill. Every line of the bill goes to
// edit_purchase_bill together; the server checks the tax and decides what it
// changes. Online only, against the server's copy of the bill.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart'
    show tenantProfileProvider;
import 'package:mobile_app/features/purchases/data/purchase_bill.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst_server.dart';
import 'package:mobile_app/features/purchases/presentation/purchase_gst_widgets.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:mobile_app/core/plan/plan_lock.dart' show currentPlanLock;
import 'package:mobile_app/core/plan/renew_poster.dart' show PlanLockedScreen, planEndedSaveFailure;

class EditBillGstScreen extends ConsumerStatefulWidget {
  final String billId;
  const EditBillGstScreen({super.key, required this.billId});

  @override
  ConsumerState<EditBillGstScreen> createState() => _EditBillGstScreenState();
}

class _EditBillGstScreenState extends ConsumerState<EditBillGstScreen> {
  // Plan-ended lock (20270210): decided once, when the screen opens.
  late final bool _planLocked = currentPlanLock(ref).locked;

  List<double?>? _rates;
  List<bool> _fromProduct = const [];
  bool _inclusive = true; // saved amounts are the bill total
  bool _saving = false;

  static const _mon = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];

  String _short(String? d) {
    final dt = DateTime.tryParse(d ?? '');
    return dt == null ? '' : '${dt.day} ${_mon[dt.month - 1]}';
  }

  void _seed(PurchaseBill bill) {
    if (_rates != null) return;
    // A line's saved rate first; else the product's rate ("Fill rates from
    // products").
    _rates = [for (final l in bill.lines) l.taxRate ?? l.productTaxRate];
    _fromProduct = [
      for (final l in bill.lines) l.taxRate == null && l.productTaxRate != null
    ];
  }

  Future<void> _pickRate(PurchaseBill bill, int i) async {
    final l = bill.lines[i];
    // A line that already has GST keeps it: this screen adds GST only.
    if (l.hasGst) return;
    final c = await showGstRateSheet(context,
        productName: l.productName, current: _rates![i], productRate: l.productTaxRate);
    if (c == null || !mounted) return;
    setState(() {
      _rates![i] = c.rate;
      _fromProduct[i] = c.rate != null && c.rate == l.productTaxRate && l.taxRate == null;
    });
  }

  /// A refusal says why; anything else may have landed.
  static String _failText(Object e) {
    if (e is! PostgrestException) {
      return 'Could not confirm the change. Open the bill again to check before trying again.';
    }
    final g = purchaseGstRefusal(e.message);
    return g == null ? 'Not saved: ${e.message}' : 'Not saved. ${g.title}. ${g.whatToDo}';
  }

  Future<void> _save(PurchaseBill bill, PurchaseGstShop shop) async {
    if (_saving) return;
    if (!PurchaseGstPayload.on) {
      // The server does not have the purchase-bill rules (20270163) yet.
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Adding GST to saved bills is not switched on yet.'),
          behavior: SnackBarBehavior.floating));
      return;
    }
    final tenantId = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    if (tenantId == null) return;
    setState(() => _saving = true);
    final params = addGstBillParams(
      tenantId: tenantId,
      bill: bill,
      rates: _rates!,
      inclusive: _inclusive,
      shop: shop,
      userId: supabase.auth.currentUser?.id,
    );
    try {
      await supabase.rpc('edit_purchase_bill', params: params);
      ref.invalidate(purchaseBillProvider(widget.billId));
      if (!mounted) return;
      Navigator.pop(context, true);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('GST added to the bill'), behavior: SnackBarBehavior.floating));
    } catch (e) {
      if (planEndedSaveFailure(context, e)) return;
      debugPrint('[editBillGst] edit_purchase_bill failed: $e');
      if (!mounted) return;
      // A refusal says why; anything else may have landed.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_failText(e)),
        backgroundColor: Bl.redDeep,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 8),
      ));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_planLocked) return const PlanLockedScreen();
    ref.watch(purchaseGstServerProvider); // rebuild once the server is known
    final billAsync = ref.watch(purchaseBillProvider(widget.billId));
    final shop = PurchaseGstShop.fromProfile(ref.watch(tenantProfileProvider).valueOrNull);
    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: billAsync.when(
          loading: () => const Column(children: [
            BlBackHeader(title: 'Edit Bill'),
            Expanded(child: Center(child: CircularProgressIndicator(color: Bl.amber, strokeWidth: 2))),
          ]),
          error: (e, _) => Column(children: [
            const BlBackHeader(title: 'Edit Bill'),
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text('Could not open the bill. Check your internet and try again.',
                      textAlign: TextAlign.center, style: Bl.inter(13.5, c: Bl.redDeep, h: 1.5)),
                ),
              ),
            ),
          ]),
          data: (bill) {
            _seed(bill);
            final rates = _rates!;
            final taxes = [
              for (var i = 0; i < bill.lines.length; i++)
                computePurchaseLineTax(
                    amount: r2(bill.lines[i].totalAmount - bill.lines[i].roundOff),
                    rate: rates[i],
                    inclusive: _inclusive,
                    shop: shop,
                    supplierGstin: bill.supplierGstin),
            ];
            final totals = BillGstTotals.of(taxes);
            final g = cleanGstin(bill.supplierGstin);
            final sub = [
              bill.supplierName ?? 'Supplier',
              if ((bill.billNo ?? '').trim().isNotEmpty) bill.billNo!.trim(),
              _short(bill.date),
            ].where((e) => e.isNotEmpty).join(' · ');
            final anyFromProduct = _fromProduct.any((x) => x);

            return Column(
              children: [
                const BlBackHeader(title: 'Edit Bill'),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(18, 4, 18, 16),
                    children: [
                      Text('Add GST to this bill',
                          style: Bl.tight(22, w: FontWeight.w700, ls: -0.03)),
                      const SizedBox(height: 4),
                      Text(sub, style: Bl.inter(13, c: Bl.body, h: 1.4)),
                      const SizedBox(height: 4),
                      if (isValidGstin(g))
                        GstinOkBox(gstin: g, homeState: shop.homeState, short: true)
                      else
                        const GstAmberNote(
                            title: 'No GSTIN saved for this supplier',
                            text: 'The GST is recorded, but no credit can be claimed for it.'),
                      GstPricesModeSwitch(
                        includeGst: _inclusive,
                        hint: gstPricesHint(_inclusive, editing: true),
                        onChanged: (v) => setState(() => _inclusive = v),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Row(children: [
                          Expanded(
                            child: Text(
                                '${bill.lines.length} ${bill.lines.length == 1 ? 'item' : 'items'}'.toUpperCase(),
                                style: Bl.eyebrow),
                          ),
                          if (anyFromProduct)
                            Container(
                              height: 34,
                              padding: const EdgeInsets.symmetric(horizontal: 13),
                              decoration: BoxDecoration(
                                  color: Bl.ink, borderRadius: BorderRadius.circular(999)),
                              child: Row(mainAxisSize: MainAxisSize.min, children: [
                                const BlIcon(BlIcons.check, size: 13, color: Bl.white, stroke: 2.6),
                                const SizedBox(width: 6),
                                Text('Rates filled from products',
                                    style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.white)),
                              ]),
                            ),
                        ]),
                      ),
                      for (var i = 0; i < bill.lines.length; i++)
                        _card(bill, i, taxes[i]),
                    ],
                  ),
                ),
                GstTotalsDock(totals),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
                  child: BlButton('Save changes',
                      loading: _saving,
                      onTap: _saving ? null : () => _save(bill, shop)),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _card(PurchaseBill bill, int i, PurchaseLineTax t) {
    final l = bill.lines[i];
    Widget box(String label, String v, int flex) => Expanded(
          flex: flex,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
                color: Bl.white,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: kGstLine)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: Bl.inter(11, w: FontWeight.w500, c: kGstMute)),
              Text(v,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Bl.tight(14.5, w: FontWeight.w600, ls: 0)),
            ]),
          ),
        );
    final q = l.quantity == l.quantity.roundToDouble()
        ? l.quantity.toStringAsFixed(0)
        : l.quantity.toString();
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      decoration: BoxDecoration(color: Bl.wellSoft, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.productName, style: Bl.tight(14.5, w: FontWeight.w600)),
          const SizedBox(height: 9),
          Row(children: [
            box('Qty', q, 10),
            const SizedBox(width: 6),
            box('Unit price', Money.inr(l.unitPrice), 10),
            const SizedBox(width: 6),
            box('Amount', Money.inr(l.totalAmount), 15),
          ]),
          GstLineRow(
            rate: _rates![i],
            state: _rates![i] == null ? GstChipState.blank : GstChipState.ok,
            note: _rates![i] != null && _fromProduct[i] ? 'from product' : null,
            right: _rates![i] == null
                ? 'not recorded'
                : _inclusive
                    ? 'incl. ${Money.inr(t.tax)}'
                    : '+ ${Money.inr(t.tax)}',
            onTap: () => _pickRate(bill, i),
          ),
        ],
      ),
    );
  }
}
