import 'dart:io';

/// The words drawn on a PDF, read back from the PDF itself.
List<String> printed(List<int> pdf) => [for (final page in printedPages(pdf)) ...page];

/// The same, page by page.
List<List<String>> printedPages(List<int> pdf) {
  final raw = String.fromCharCodes(pdf);
  final out = <List<String>>[];
  for (final m in RegExp(r'stream\r?\n').allMatches(raw)) {
    if (raw.substring(m.start - 3, m.start) == 'end') continue;
    final end = raw.indexOf('endstream', m.end);
    String body;
    try {
      body = String.fromCharCodes(zlib.decode(pdf.sublist(m.end, end)));
    } catch (_) {
      continue; // not a drawing
    }
    final words = [...RegExp(r'\(((?:\\.|[^\\)])*)\)').allMatches(body).map((t) => t[1]!)];
    if (words.isNotEmpty) out.add(words);
  }
  return out;
}
