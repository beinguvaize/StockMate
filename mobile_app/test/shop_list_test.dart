// "I could not get the list" must never be shown as "the list is empty".
// See lib/core/database/shop_list.dart for the fault this guards.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';

void main() {
  group('(a) no shop context yet', () {
    ProviderContainer noShop() {
      final c = ProviderContainer(overrides: [
        tenantContextProvider.overrideWith((ref) async => null),
      ]);
      addTearDown(c.dispose);
      return c;
    }

    test('clients: not loaded, never an empty list', () async {
      await expectLater(noShop().read(clientsProvider.future),
          throwsA(isA<ShopNotReady>()));
    });

    test('suppliers: not loaded, never an empty list', () async {
      await expectLater(noShop().read(suppliersProvider.future),
          throwsA(isA<ShopNotReady>()));
    });

    test('client payments: not loaded, never an empty list', () async {
      await expectLater(noShop().read(clientPaymentsProvider.future),
          throwsA(isA<ShopNotReady>()));
    });
  });

  group('(b) zero rows online while the phone holds rows', () {
    test('session lapsed: the held copy stays', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => [],
        held: () async => ['Asha', 'Ravi'],
        sessionValid: () => false,
      );
      expect(rows, ['Asha', 'Ravi']);
    });

    test('session lapsed, only the Drift cache: the cache stays', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => [],
        cache: () async => ['Asha'],
        sessionValid: () => false,
      );
      expect(rows, ['Asha']);
    });

    test('session lapsed, nothing saved: an error, not "nobody"', () async {
      await expectLater(
        loadShopList<String>(
          tag: 't',
          online: () async => [],
          cache: () async => [],
          sessionValid: () => false,
        ),
        throwsA(isA<ShopListUnavailable>()),
      );
    });

    test('session valid: the server\'s zero is believed', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => [],
        held: () async => ['Asha'],
        sessionValid: () => true,
      );
      expect(rows, isEmpty);
    });
  });

  group('(c) offline', () {
    test('nothing saved: an error state, not "Nobody owes you"', () async {
      await expectLater(
        loadShopList<String>(
          tag: 't',
          online: () async => throw Exception('SocketException: offline'),
          held: () async => null,
          cache: () async => [],
          sessionValid: () => true,
        ),
        // The real error, not a made-up one: the support codes read it.
        throwsA(isA<Exception>().having(
            (e) => '$e', 'message', contains('SocketException'))),
      );
    });

    test('a held copy: shown', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => throw Exception('offline'),
        held: () async => ['Asha'],
        sessionValid: () => true,
      );
      expect(rows, ['Asha']);
    });

    test('a trusted held copy that is empty is a real answer', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => throw Exception('offline'),
        held: () async => const [],
        sessionValid: () => true,
      );
      expect(rows, isEmpty);
    });

    test('only the Drift cache: shown', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => throw Exception('offline'),
        cache: () async => ['Asha'],
        sessionValid: () => true,
      );
      expect(rows, ['Asha']);
    });
  });

  group('(d) a genuinely new shop', () {
    test('zero clients with a good session: the normal empty state', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => [],
        held: () async => null,
        cache: () async => [],
        sessionValid: () => true,
      );
      expect(rows, isEmpty);
    });

    test('rows online are shown as they are', () async {
      final rows = await loadShopList<String>(
        tag: 't',
        online: () async => ['Asha'],
        held: () async => ['old'],
        sessionValid: () => false,
      );
      expect(rows, ['Asha']);
    });
  });
}
