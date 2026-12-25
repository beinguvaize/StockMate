import 'package:mobile_app/features/invoices/data/models/invoice.dart';

/// invoice id and bill id -> the invoice's number, for the invoices that have one.
Map<String, String> invoiceNumbersById(Iterable<Invoice> invoices) => {
      for (final i in invoices)
        if ((i.invoiceNumber ?? '').trim().isNotEmpty) ...{
          i.id: i.invoiceNumber!.trim(),
          if (i.saleId != null) i.saleId!: i.invoiceNumber!.trim(),
        },
    };

/// The PDF's file name: the invoice number, or the whole id when there is none.
/// The first characters of an id are the same for many invoices. Anything a file
/// name cannot hold, such as the / of INV/2026-27/0001, becomes -.
String invoicePdfName(String kind, Invoice invoice) {
  final number = (invoice.invoiceNumber ?? '').trim();
  final name = (number.isEmpty ? invoice.id : number)
      .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-');
  return '$kind-$name.pdf';
}
