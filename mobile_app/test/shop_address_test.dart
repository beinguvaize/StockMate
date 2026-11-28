import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/data/shop_address.dart';
import 'package:mobile_app/features/settings/presentation/edit_business_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// The shop address as parts on the phone (approved address-01 to 06).

final _withParts = BusinessProfile.fromJson({
  'tenant_id': 'T1', 'name': 'Test Shop', 'state': 'Karnataka', 'state_code': '29',
  'address': '14, 2nd Cross, Jayanagar, Near Ashoka Pillar, Bengaluru - 560041',
  'address_line1': '14, 2nd Cross', 'address_area': 'Jayanagar', 'address_landmark': 'Near Ashoka Pillar',
  'address_city': 'Bengaluru', 'address_pin': '560041',
});
final _older = BusinessProfile.fromJson({
  'tenant_id': 'T1', 'name': 'Test Shop', 'state': 'Karnataka',
  'address': '14, 2nd Cross, Jayanagar, Bengaluru, Karnataka 560041',
  'address_line1': null, 'address_area': null, 'address_landmark': null, 'address_city': null, 'address_pin': null,
});
final _noColumns = BusinessProfile.fromJson({'tenant_id': 'T1', 'name': 'Test Shop', 'address': 'One line'});

class _FakeSaver implements BusinessSaver {
  Object? addressError;
  Object? detailsError;
  Map<String, dynamic>? row;
  AddressParts? sentParts;
  String? sentState;
  Map<String, dynamic>? sentDetails;
  int rereads = 0;

  @override
  Future<void> saveAddress(AddressParts parts, String state) async {
    sentParts = parts;
    sentState = state;
    if (addressError != null) throw addressError!;
  }

  @override
  Future<void> saveDetails(String tenantId, Map<String, dynamic> updates) async {
    sentDetails = updates;
    if (detailsError != null) throw detailsError!;
  }

  @override
  Future<Map<String, dynamic>?> reread(String tenantId) async {
    rereads++;
    return row;
  }
}

Future<EditBusinessResult?> _open(WidgetTester t, BusinessProfile p, _FakeSaver saver,
    {List<EditBusinessResult?>? out}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    home: Builder(
      builder: (ctx) => Scaffold(
        body: Center(
          child: TextButton(
            onPressed: () async {
              final r = await Navigator.of(ctx).push<EditBusinessResult>(MaterialPageRoute(
                builder: (_) => EditBusinessScreen(profile: p, tenantId: 'T1', saver: saver),
              ));
              out?.add(r);
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  ));
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
  return null;
}

Finder _field(String label) => find.ancestor(of: find.text(label), matching: find.byType(Column)).first;

Future<void> _type(WidgetTester t, String label, String text) async {
  final f = find.descendant(of: _field(label), matching: find.byType(TextField));
  await t.enterText(f, text);
  await t.pump();
}

void main() {
  group('the rules', () {
    test('one line, same order as the web and the server', () {
      expect(joinAddress(const AddressParts(line1: '14, 2nd Cross', area: 'Jayanagar', landmark: 'Near the bus stop', city: 'Bengaluru', pin: '560041')),
          '14, 2nd Cross, Jayanagar, Near the bus stop, Bengaluru - 560041');
      expect(joinAddress(const AddressParts(line1: '  14,  2nd\nCross, ', area: ',Jayanagar ,', city: 'Bengaluru', pin: '560041')),
          '14, 2nd Cross, Jayanagar, Bengaluru - 560041');
    });
    test('feature detection from the row', () {
      expect(_withParts.hasAddressParts, isTrue);
      expect(_older.hasAddressParts, isTrue);
      expect(_noColumns.hasAddressParts, isFalse);
      expect(isOlderShopAddress(_older), isTrue);
      expect(isOlderShopAddress(_withParts), isFalse);
      expect(isOlderShopAddress(_noColumns), isFalse);
    });
    test('an older shop: the old line unchanged in the street line, nothing guessed', () {
      expect(addressFormFrom(_older), AddressParts(line1: _older.address!));
    });
    test('read view: three lines, landmark on its own', () {
      final l = addressReadLines(_withParts)!;
      expect(l.first, '14, 2nd Cross, Jayanagar');
      expect(l.landmark, 'Near Ashoka Pillar');
      expect(l.last, 'Bengaluru 560041, Karnataka');
      expect(addressReadLines(_older), isNull);
    });
    test('field errors in the drawn words', () {
      final e = addressErrors(const AddressParts(line1: '14', area: 'J', city: '', pin: '56004'), 'Karnataka');
      expect(e, {'city': 'Add the city.', 'pin': 'Must be 6 digits. This has 5.'});
      expect(fixFieldsText(2), 'Fix the 2 marked fields to save.');
      expect(addressErrors(const AddressParts(line1: '14', area: 'J', city: 'B', pin: '560041'), null)['state'], 'Choose the state.');
    });
    test('a refusal is refused; a lost reply is not', () {
      final refused = addressWriteOutcome(const PostgrestException(message: 'Only the shop owner can change business details.', code: '42501'));
      expect(refused.refused, isTrue);
      expect(refused.reason, 'Only the shop owner can change business details.');
      expect(addressWriteOutcome(TimeoutException('x')).refused, isFalse);
      expect(addressWriteOutcome(const PostgrestException(message: 'Bad gateway', code: '502')).refused, isFalse);
      expect(addressWriteOutcome(Exception('SocketException: Failed host lookup')).refused, isFalse);
    });
    test('the re-read compares tidy parts, empty as null', () {
      final row = {'address_line1': '14, 2nd Cross', 'address_area': 'Jayanagar', 'address_landmark': null,
        'address_city': 'Bengaluru', 'address_pin': '560041', 'state': 'Karnataka'};
      expect(rowHolds(row, const AddressParts(line1: ' 14, 2nd Cross ', area: 'Jayanagar', city: 'Bengaluru', pin: '560041'), 'Karnataka'), isTrue);
      expect(rowHolds(row, const AddressParts(line1: '14, 2nd Cross', area: 'Jayanagar', city: 'Bengaluru', pin: '560042'), 'Karnataka'), isFalse);
    });
    test('state codes', () {
      expect(stateCodeFor('Karnataka'), '29');
      expect(stateCodeFor('Jammu and Kashmir'), '01');
      expect(stateCodeFor('Nowhere'), isNull);
    });
  });

  group('Edit business', () {
    testWidgets('editing: labels in setup order, State, Save changes (address-02)', (t) async {
      await _open(t, _withParts, _FakeSaver());
      expect(find.text('Edit business'), findsOneWidget);
      for (final l in ['Business name', 'Building / shop no. and street', 'Area / locality', 'City', 'PIN code', 'State']) {
        // The label (and, where the well is empty-styled, the same word as its placeholder).
        expect(find.text(l), findsWidgets, reason: l);
      }
      expect(find.textContaining('Optional'), findsOneWidget);
      expect(find.text('6 digits'), findsOneWidget);
      expect(find.text('Decides CGST and SGST, or IGST, on your bills.'), findsOneWidget);
      expect(find.text('Karnataka'), findsOneWidget);
      expect(find.text('Save changes'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('older shop: prompt, old line in the street line, e.g. placeholders (address-03)', (t) async {
      await _open(t, _older, _FakeSaver());
      expect(find.textContaining('Add City and PIN code.'), findsOneWidget);
      expect(find.text(_older.address!), findsOneWidget);
      expect(find.text('e.g. Bengaluru'), findsOneWidget);
      expect(find.text('e.g. 560001'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('field errors stop the save (address-04)', (t) async {
      final saver = _FakeSaver();
      await _open(t, _withParts, saver);
      await _type(t, 'City', '');
      await _type(t, 'PIN code', '56004');
      await t.tap(find.text('Save changes'));
      await t.pumpAndSettle();
      expect(find.text('Fix the 2 marked fields to save.'), findsOneWidget);
      expect(find.text('Add the city.'), findsOneWidget);
      expect(find.text('Must be 6 digits. This has 5.'), findsOneWidget);
      expect(saver.sentParts, isNull);
      expect(saver.sentDetails, isNull);
    });

    testWidgets("a refusal shows the server's words, keeps typing, offers Try again (address-05)", (t) async {
      final saver = _FakeSaver()
        ..addressError = const PostgrestException(message: 'Only the shop owner can change business details.', code: '42501');
      await _open(t, _withParts, saver);
      await _type(t, 'Area / locality', 'Basavanagudi');
      await t.tap(find.text('Save changes'));
      await t.pumpAndSettle();
      expect(find.textContaining('Address not saved.'), findsOneWidget);
      expect(find.textContaining('“Only the shop owner can change business details.”'), findsOneWidget);
      expect(find.textContaining('Ask the owner, or sign in as the owner.'), findsOneWidget);
      expect(find.text('Basavanagudi'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(saver.sentDetails, isNull, reason: 'nothing else is sent after a refusal');
    });

    testWidgets('a lost reply is never "not saved": Could not confirm, Check again re-reads', (t) async {
      final saver = _FakeSaver()..addressError = TimeoutException('lost');
      final out = <EditBusinessResult?>[];
      await _open(t, _withParts, saver, out: out);
      await _type(t, 'Area / locality', 'Basavanagudi');
      await t.tap(find.text('Save changes'));
      await t.pumpAndSettle();
      expect(find.textContaining('Could not confirm the save.'), findsOneWidget);
      expect(find.textContaining('not saved'), findsNothing);
      expect(find.textContaining('Not saved'), findsNothing);
      saver.row = {'name': 'Test Shop', 'address_line1': '14, 2nd Cross', 'address_area': 'Basavanagudi',
        'address_landmark': 'Near Ashoka Pillar', 'address_city': 'Bengaluru', 'address_pin': '560041', 'state': 'Karnataka'};
      await t.tap(find.text('Check again'));
      await t.pumpAndSettle();
      expect(saver.rereads, 1);
      expect(out, [EditBusinessResult.address]);
    });

    testWidgets('saved: parts through set_shop_address, details without the line', (t) async {
      final saver = _FakeSaver();
      final out = <EditBusinessResult?>[];
      await _open(t, _withParts, saver, out: out);
      await _type(t, 'PIN code', '560042');
      await t.tap(find.text('Save changes'));
      await t.pumpAndSettle();
      expect(saver.sentParts?.pin, '560042');
      expect(saver.sentState, 'Karnataka');
      expect(saver.sentDetails!.containsKey('address'), isFalse, reason: 'the line would clear the parts');
      expect(out, [EditBusinessResult.address]);
    });

    testWidgets('an older shop changing only its phone is not made to add City and PIN', (t) async {
      final saver = _FakeSaver();
      final out = <EditBusinessResult?>[];
      await _open(t, _older, saver, out: out);
      await t.scrollUntilVisible(find.text('Phone'), 200, scrollable: find.byType(Scrollable).first);
      await _type(t, 'Phone', '98450 00000');
      await t.tap(find.text('Save changes'));
      await t.pumpAndSettle();
      expect(saver.sentParts, isNull);
      expect(saver.sentDetails!['phone'], '98450 00000');
      expect(saver.sentDetails!.containsKey('address'), isFalse);
      expect(out, [EditBusinessResult.details]);
    });

    testWidgets('a server without parts: one Address field, saved as before', (t) async {
      final saver = _FakeSaver();
      final out = <EditBusinessResult?>[];
      await _open(t, _noColumns, saver, out: out);
      expect(find.text('Building / shop no. and street'), findsNothing);
      expect(find.text('Address'), findsOneWidget);
      await _type(t, 'Address', 'Two line');
      await t.tap(find.text('Save changes'));
      await t.pumpAndSettle();
      expect(saver.sentParts, isNull);
      expect(saver.sentDetails!['address'], 'Two line');
      expect(out, [EditBusinessResult.address]);
    });
  });
}
