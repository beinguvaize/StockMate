// The server answers at most 1,000 rows a request. A report reads a page at a
// time to the end, and a read that stops part way is an error: never a total
// of part of the rows.

import 'package:flutter/foundation.dart' show visibleForTesting;

/// The server's most rows an answer. Tests of whole screens make it small, so
/// a few rows are several pages.
@visibleForTesting
int reportPageSize = 1000;

const _ceiling = 50000; // far above any shop today

class ReportReadIncomplete implements Exception {
  final String what;
  final int read;
  const ReportReadIncomplete(this.what, this.read);

  @override
  String toString() => 'Could not read all $what: $read read';
}

/// Every row of one query. [page] asks for rows [from]..[to] of it, in a fixed
/// order.
Future<List<Map<String, dynamic>>> readAllRows(
    String what, Future<List<dynamic>> Function(int from, int to) page) async {
  final out = <Map<String, dynamic>>[];
  for (var from = 0; from < _ceiling; from += reportPageSize) {
    final List<dynamic> rows;
    try {
      rows = await page(from, from + reportPageSize - 1);
    } catch (_) {
      if (out.isEmpty) rethrow;
      throw ReportReadIncomplete(what, out.length);
    }
    out.addAll(List<Map<String, dynamic>>.from(rows));
    if (rows.length < reportPageSize) return out;
  }
  throw ReportReadIncomplete(what, out.length);
}
