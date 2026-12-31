import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/crm_screen.dart';

// A client row on the Clients list: a very long name, an 8-digit balance and
// an old-bill pill, 360 wide, text x1.0 / 1.3 / 2.0. flutter_test fails on
// any RenderFlex overflow.
void main() {
  for (final scale in [1.0, 1.3, 2.0]) {
    for (final owed in [98765432.0, -98765432.0, 0.0]) {
      testWidgets('client row: no overflow at 360 wide, text x$scale, balance $owed', (t) async {
        t.view.physicalSize = const Size(360, 800);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        await t.pumpWidget(MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(size: const Size(360, 800), textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: Column(children: [
                CrmPartyRow(
                  client: true,
                  name: 'Sri Venkateshwara Wholesale Provision and General Stores Private Limited',
                  owed: owed,
                  aging: const PartyAging(d60plus: 98765432, unpaidBills: 128, oldestDays: 412),
                  detail: '+91 98765 43210',
                  onTap: () {},
                ),
              ]),
            ),
          ),
        ));
        expect(t.takeException(), isNull);
      });
    }
  }

  testWidgets('a normal balance at normal text is not shrunk; the name keeps the rest', (t) async {
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          CrmPartyRow(client: true, name: 'Ramesh Provisions', owed: 18450, aging: null, detail: null, onTap: () {}),
        ]),
      ),
    ));
    final fitted = t.widget<FittedBox>(find.ancestor(of: find.byKey(const Key('bl-balance-figure')), matching: find.byType(FittedBox)).first);
    expect(fitted.fit, BoxFit.scaleDown);
    final figure = t.getSize(find.byKey(const Key('bl-balance-figure')));
    final box = t.getSize(find.ancestor(of: find.byKey(const Key('bl-balance-figure')), matching: find.byType(FittedBox)).first);
    expect(box.width, closeTo(figure.width, 0.5)); // drawn at full size
    expect(t.getSize(find.text('Ramesh Provisions')).width, greaterThan(0));
  });
}
