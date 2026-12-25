// The statement on paper is built for any number of rows, with paise and with
// money paid ahead. PAPER_OUT=<folder> keeps the files to look at.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/statement_pdf_screen.dart';

StatementPdfData _data(int rows, {double opening = 0, double lastPay = 0}) {
  final lines = <StatementPdfLine>[];
  var bal = opening, billed = 0.0, received = 0.0;
  for (var i = 1; i <= rows; i++) {
    final last = i == rows && lastPay > 0;
    final pay = last || i % 3 == 0;
    final amt = last ? lastPay : 100.0 + i * 37.35;
    bal += pay ? -amt : amt;
    pay ? received += amt : billed += amt;
    lines.add((
      date: '${(i - 1) ~/ 2 + 1} Dec',
      details: pay ? 'Payment · Cash · on Bill ${i - 1}' : 'Bill $i',
      billed: pay ? 0 : amt,
      received: pay ? amt : 0,
      balance: bal,
    ));
  }
  return StatementPdfData(
    shopName: 'Sample Shop',
    shopLines: const ['12 Market Road, Sample Town', 'GSTIN 32AAAAA0000A1Z5 · 90000 00000'],
    clientName: 'Sample Customer',
    clientLine: 'Station Road · 90000 00001 · GSTIN 32BBBBB0000B1Z4',
    range: '1 Dec 2026 to 25 Dec 2026',
    openingDate: '1 Dec',
    opening: opening,
    closing: bal,
    billed: billed,
    received: received,
    lines: lines,
    generated: '25 Dec 2026',
  );
}

/// The words of a PDF set in the built-in font (the one without a rupee sign;
/// the fonts are never fetched in a test).
String _words(Uint8List pdf) {
  final raw = latin1.decode(pdf);
  final out = StringBuffer();
  for (final m in RegExp(r'stream\r?\n').allMatches(raw)) {
    if (raw.substring(m.start - 3 < 0 ? 0 : m.start - 3, m.start) == 'end') continue;
    final end = raw.indexOf('endstream', m.end);
    String page;
    try {
      page = latin1.decode(zlib.decode(pdf.sublist(m.end, end)));
    } on FormatException {
      continue; // not a page: a font or a picture
    }
    for (final t in RegExp(r'\[\(((?:\\.|[^\\)])*)\)\]\s*TJ').allMatches(page)) {
      out.write('${t.group(1)} ');
    }
  }
  return out.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final out = Platform.environment['PAPER_OUT'];

  for (final (name, data, pages) in [
    ('none', _data(0), 1),
    ('advance', _data(8, opening: 120.5, lastPay: 1500), 1),
    for (var n = 18; n <= 24; n++) ('n$n', _data(n), n < 22 ? 1 : 2),
    ('n90', _data(90), 4),
  ]) {
    test('$name: $pages page(s)', () async {
      final r = await buildStatementPdf(data);
      if (out != null) File('$out/$name.pdf').writeAsBytesSync(r.bytes);
      expect(r.pages, pages);
    });
  }

  test('without the fetched font a refund says Rs, as the big figure does', () async {
    const d = 'Refund paid ₹100 · Cash';
    final r = await buildStatementPdf(StatementPdfData(
      shopName: 'Sample Shop',
      shopLines: const [],
      clientName: 'Sample Customer',
      clientLine: '',
      range: '1 Dec 2026 to 25 Dec 2026',
      openingDate: '1 Dec',
      opening: 0,
      closing: 100,
      billed: 100,
      received: 0,
      lines: const [
        (date: '2 Dec', details: d, billed: 100, received: 0, balance: 100),
      ],
      generated: '25 Dec 2026',
    ));
    final words = _words(r.bytes);
    expect(words, contains('Refund paid Rs 100'));
    expect(words, contains('Rs 100.00'));
  });
}
