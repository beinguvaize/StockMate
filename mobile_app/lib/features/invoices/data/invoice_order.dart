import 'package:mobile_app/features/invoices/data/models/invoice.dart';

/// The list's order: newest invoice date first, then the higher number first,
/// with digits read as a number (10000 above 9999). The server sorts numbers
/// as text, so the loaded list is put right here. The web does the same
/// (src/lib/invoiceList.js, filterInvoices). Order only, no figure.
List<Invoice> newestInvoicesFirst(Iterable<Invoice> invoices) {
  final indexed = invoices.indexed.toList();
  indexed.sort((a, b) {
    final date = (b.$2.invoiceDate ?? '').compareTo(a.$2.invoiceDate ?? '');
    if (date != 0) return date;
    final number =
        compareNumbers(b.$2.invoiceNumber ?? '', a.$2.invoiceNumber ?? '');
    return number != 0 ? number : a.$1.compareTo(b.$1); // else as the server sent them
  });
  return [for (final r in indexed) r.$2];
}

final _part = RegExp(r'\d+|\D+');

/// Compares two document numbers part by part, digits as numbers.
int compareNumbers(String a, String b) {
  final x = [for (final m in _part.allMatches(a)) m[0]!];
  final y = [for (final m in _part.allMatches(b)) m[0]!];
  for (var i = 0; i < x.length && i < y.length; i++) {
    final n = BigInt.tryParse(x[i]), m = BigInt.tryParse(y[i]);
    final c = n != null && m != null ? n.compareTo(m) : x[i].compareTo(y[i]);
    if (c != 0) return c;
  }
  return x.length.compareTo(y.length);
}
