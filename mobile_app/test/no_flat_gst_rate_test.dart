// Guard: the phone never assumes a flat GST rate.
//
// Input tax credit, outward tax and the GSTR-3B sum come from the server
// (get_gstr3b_inward, get_gstr3b_outward, get_gstr3b_setoff). A purchase or
// line with no rate saved is "not recorded" and claims nothing. Until Dec 2026
// the phone took 18% of every paid purchase as ITC; this test fails if any
// code in lib/ brings a fixed 18% back (a `?? 18` fallback, a 1.18 divisor,
// a 0.18 multiplier, a rate field that starts at 18).
//
// Offering 18 as one choice in a list of slabs (0, 5, 12, 18, 28) is fine and
// is not matched.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final List<RegExp> flatRatePatterns = [
  RegExp(r"\?\?\s*'?18(\.0)?'?\b"), // rate ?? 18
  RegExp(r'\b1\.18\b'), // amount / 1.18
  RegExp(r'\*\s*0?\.18\b'), // amount * 0.18
  RegExp(r'\*\s*18(\.0)?\s*/\s*100'), // amount * 18 / 100
  RegExp(r'/\s*118\b'), // amount * 18 / 118
  RegExp(r"(rate|Rate)\w*\s*=\s*'?18(\.0)?'?\s*[;,)]"), // gstRate = 18;
];

List<String> flatRateHits(String source) {
  final hits = <String>[];
  final lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final code = lines[i].split('//').first; // comments may mention 18%
    if (flatRatePatterns.any((p) => p.hasMatch(code))) {
      hits.add('${i + 1}: ${lines[i].trim()}');
    }
  }
  return hits;
}

void main() {
  test('the guard catches the shapes a flat 18% takes', () {
    for (final bad in [
      'final rate = p.taxRate ?? 18;',
      "final r = m['gst_rate'] ?? '18';",
      'final taxable = total / 1.18;',
      'final itc = paid * 0.18;',
      'final itc = paid * 18 / 100;',
      'final itc = paid * 18 / 118;',
      "String _gstRate = '18';",
      'double gstRate = 18.0;',
    ]) {
      expect(flatRateHits(bad), isNotEmpty, reason: bad);
    }
  });

  test('a slab list and comments are not flat rates', () {
    for (final ok in [
      'const kGstSlabs = [0, 5, 12, 18, 28];',
      "{'label': 'GST 18%', 'rate': 18.0, 'cess': 0.0},",
      '// it used to take 18% of every purchase',
      'padding: const EdgeInsets.fromLTRB(18, 4, 18, 16),',
      "final r = m['gst_rate'] ?? 0;",
    ]) {
      expect(flatRateHits(ok), isEmpty, reason: ok);
    }
  });

  test('no file in lib/ assumes a flat 18% GST rate', () {
    final offenders = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart') || f.path.endsWith('.g.dart')) {
        continue;
      }
      for (final hit in flatRateHits(f.readAsStringSync())) {
        offenders.add('${f.path}:$hit');
      }
    }
    expect(offenders, isEmpty,
        reason: 'GST must come from the saved bill or the server, never a '
            'fixed 18%. Found:\n${offenders.join('\n')}');
  });
}
