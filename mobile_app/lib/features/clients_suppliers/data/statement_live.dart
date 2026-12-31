import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';

// Which bills and invoices a client statement lists. Port of the web's rule
// (src/lib/clientStatement.js: isLiveBill, liveInvoices). Display only.

/// Does the database count this bill in the client's balance? Not once it is
/// voided, nor when its UPI payment failed.
bool isLiveBill(Sale s) =>
    (s.status ?? '').toUpperCase() != 'VOIDED' &&
    !const ['VOIDED', 'FAILED'].contains((s.paymentStatus ?? '').toUpperCase());

/// The invoices that still stand for a bill. Voiding a bill marks its invoice
/// CANCELLED; the bill itself decides when the phone holds it, the invoice's
/// own status when it does not. A live bill whose invoice was cancelled then
/// counts as a bill without one.
List<Invoice> liveInvoices(List<Invoice> invoices, List<Sale> sales) {
  final gone = {for (final s in sales) if (!isLiveBill(s)) s.id};
  return [
    for (final i in invoices)
      if ((i.status ?? '').toUpperCase() != 'CANCELLED' &&
          !gone.contains(i.saleId))
        i,
  ];
}
