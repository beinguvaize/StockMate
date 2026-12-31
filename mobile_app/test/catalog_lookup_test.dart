// Barcode fill: which codes are looked up and what the shop's lists match.
// The barcode cases are shared with the web and the server.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/utils/barcode.dart';
import 'package:mobile_app/features/inventory/data/catalog_lookup.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  final cases = (jsonDecode(File('../shared/fixtures/gtin_cases.json').readAsStringSync()) as Map)['cases'] as List;
  for (final c in cases.cast<Map<String, dynamic>>()) {
    test('barcode "${c['input']}": ${c['why']}', () => expect(lookupCode('${c['input']}'), c['code']));
  }
  test('the case file has cases', () => expect(cases.length, greaterThan(30)));

  test('the shop\'s own category, in its own spelling', () {
    const own = ['Grocery', 'Oils', 'dairy', 'Bakeries', 'Glass'];
    expect(shopCategory('Dairy', own), 'dairy');
    expect(shopCategory('Oil', own), 'Oils');
    expect(shopCategory('Bakery', own), 'Bakeries');
    expect(shopCategory('Tea & Coffee', ['Tea', 'Tea and Coffee', 'Tea-Coffee']), 'Tea-Coffee');
    expect(shopCategory('Snacks', own), isNull);
    expect(shopCategory(null, own), isNull);
  });

  test('a barcode already on a product, with or without the leading 0', () {
    expect(sameBarcode('012345678905', '012345678905'), isTrue);
    expect(sameBarcode('0012345678905', '012345678905'), isTrue);
    expect(sameBarcode('600000000019', '0600000000019'), isTrue);
    expect(sameBarcode(' SHELF-1 ', 'SHELF-1'), isTrue);
    expect(sameBarcode('12345678905', '012345678905'), isFalse);
    expect(sameBarcode('', ''), isFalse);
    expect(sameBarcode('1', null), isFalse);
  });

  test('an answer without a name is no answer', () {
    expect(CatalogItem.fromJson({'display_name': ' '}), isNull);
    expect(CatalogItem.fromJson('x'), isNull);
    expect(CatalogItem.fromJson({'display_name': 'Soap', 'brand': ''})!.brand, isNull);
  });

  test('the real call: one POST with the barcode alone; a 404 says nothing, a 500 "could not"', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final sent = <http.Request>[];
    var status = 200;
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async {
        sent.add(r);
        return http.Response(jsonEncode({'status': 'found', 'item': {'display_name': 'Test Soap 75 g'}}), status, headers: {'content-type': 'application/json'});
      }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final ask = c.read(catalogAskProvider);
    final (kind, item) = await lookupBarcode('8900000000012', ask);
    expect((kind, item?.name, item?.source), (LookKind.found, 'Test Soap 75 g', 'Open Food Facts'));
    expect((sent.single.method.toUpperCase(), sent.single.url.path), ('POST', '/functions/v1/catalog-lookup'));
    expect(jsonDecode(sent.single.body), {'barcode': '8900000000012'});
    status = 404;
    expect(await lookupBarcode('8900000000012', ask), (LookKind.nothing, null));
    status = 500;
    expect(await lookupBarcode('8900000000012', ask), (LookKind.fail, null));
  });
}
