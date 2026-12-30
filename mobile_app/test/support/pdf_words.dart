import 'dart:io';

/// The words drawn on a PDF, read back from the PDF itself.
List<String> printed(List<int> pdf) {
  final raw = String.fromCharCodes(pdf);
  final out = <String>[];
  for (final m in RegExp(r'stream\r?\n').allMatches(raw)) {
    if (raw.substring(m.start - 3, m.start) == 'end') continue;
    final end = raw.indexOf('endstream', m.end);
    String body;
    try {
      body = String.fromCharCodes(zlib.decode(pdf.sublist(m.end, end)));
    } catch (_) {
      continue; // not a drawing
    }
    out.addAll(RegExp(r'\(((?:\\.|[^\\)])*)\)').allMatches(body).map((t) => t[1]!));
  }
  return out;
}
