// Conformance with the shared shop text style rule.
//
// The cases live in shared/fixtures/text_case.json, next to the web code that
// must pass the same file (src/lib/textCase.js). Add a case to the JSON, not
// here, so both surfaces are held to it.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/utils/text_case.dart';

Map<String, dynamic> _fixtures() {
  // flutter test runs with the package root (mobile_app/) as cwd.
  final f = File('../shared/fixtures/text_case.json');
  return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
}

void main() {
  final fx = _fixtures();
  List<Map<String, dynamic>> section(String n) =>
      (fx[n] as List).cast<Map<String, dynamic>>();

  test('the fixture file has every section and 40+ Proper Case cases', () {
    for (final n in ['proper', 'upper', 'asTyped', 'nonLatin', 'styles']) {
      expect(section(n), isNotEmpty, reason: n);
    }
    expect(section('proper').length, greaterThanOrEqualTo(40));
  });

  group('Proper Case', () {
    for (final c in section('proper')) {
      test(jsonEncode(c['input']), () {
        expect(applyTextStyle(c['input'] as String, 'proper'), c['expect']);
      });
    }
    test('is the default style', () {
      expect(applyTextStyle('PARLE G BISCUIT'), 'Parle G Biscuit');
      expect(applyTextStyle('ravi kumar', 'nonsense'), 'Ravi Kumar');
    });
  });

  group('UPPER CASE', () {
    for (final c in section('upper')) {
      test(jsonEncode(c['input']), () {
        expect(applyTextStyle(c['input'] as String, 'upper'), c['expect']);
      });
    }
  });

  group('As typed', () {
    for (final c in section('asTyped')) {
      test(jsonEncode(c['input']), () {
        expect(applyTextStyle(c['input'] as String, 'as_typed'), c['expect']);
      });
    }
  });

  group('non-Latin text is returned unchanged in every style', () {
    for (final c in section('nonLatin')) {
      test(jsonEncode(c['input']), () {
        for (final s in ['proper', 'upper', 'as_typed']) {
          expect(applyTextStyle(c['input'] as String, s), c['input']);
        }
      });
    }
  });

  group('idempotent: applying twice changes nothing', () {
    final all = [
      for (final n in ['proper', 'upper', 'asTyped', 'nonLatin'])
        for (final c in section(n)) c['input'] as String,
    ];
    for (final s in ['proper', 'upper', 'as_typed']) {
      test(s, () {
        for (final t in all) {
          final once = applyTextStyle(t, s);
          expect(applyTextStyle(once, s), once, reason: jsonEncode(t));
        }
      });
    }
  });

  group('normalizeTextStyle', () {
    for (final c in section('styles')) {
      test(jsonEncode(c['input']), () {
        expect(normalizeTextStyle(c['input']), c['expect']);
      });
    }
  });
}
