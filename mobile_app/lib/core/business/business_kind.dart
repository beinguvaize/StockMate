// The kind of shop (20270312): which pages it shows. The defaults are the
// web's src/lib/verticals.js; test/business_kinds_test.dart compares the two.
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:mobile_app/core/auth/tenant_provider.dart';

/// The switches that do something (set_shop_switch takes these).
const kSwitchKeys = [
  'inventory', 'manufacturing', 'vehicles', 'payroll', 'kot',
  'recipe_deduct', 'appointments', 'automotive', 'supermarket',
];

/// What a Shop (RETAIL) sells: tenants.sells.
const kSells = {
  'grocery': 'Grocery',
  'hardware': 'Hardware',
  'stationery': 'Stationery',
  'bakery': 'Bakery',
  'vegetables_fish': 'Vegetables or fish',
  'mobile': 'Mobile phones',
  'parts': 'Vehicle parts',
  'other': 'Other',
};

const _retail = {
  'inventory': true, 'manufacturing': true, 'vehicles': true, 'payroll': true, 'kot': false,
  'recipe_deduct': false, 'appointments': false, 'automotive': false, 'supermarket': false,
};

final _byType = {
  'RETAIL': _retail,
  'WHOLESALE': {..._retail, 'manufacturing': false},
  'RESTAURANT': {
    ..._retail, 'vehicles': false, 'kot': true, 'recipe_deduct': true,
  },
  'SERVICES': {
    ..._retail, 'manufacturing': false, 'vehicles': false, 'appointments': true,
  },
};

const _bySells = {
  'grocery': {'vehicles': false, 'manufacturing': false, 'supermarket': true},
  'vegetables_fish': {'vehicles': false, 'manufacturing': false, 'supermarket': true},
  'hardware': {'manufacturing': false},
  'stationery': {'vehicles': false, 'manufacturing': false},
  'bakery': {'vehicles': false},
  'mobile': {'vehicles': false, 'manufacturing': false},
  'parts': {'automotive': true},
  'other': <String, bool>{},
};

/// The switches a shop starts with, before its owner's own.
Map<String, bool> defaultSwitches(String type, String? sells) => {
      ...(_byType[type] ?? _retail),
      if (type == 'RETAIL') ...?_bySells[sells],
    };

/// Whether this shop's menu has [feature]. Only pages are hidden; their data
/// stays. A server that does not know kinds hides nothing.
bool shopShows(Tenant? t, String feature) {
  if (t == null || !t.knowsKinds) return true;
  final key = feature == 'logistics' ? 'vehicles' : feature;
  if (!kSwitchKeys.contains(key)) return true;
  final byHand = t.modules[key];
  if (byHand is bool) return byHand;
  // Restaurant and Services cannot be chosen: one that is keeps its menu.
  if (t.businessType != 'RETAIL' && t.businessType != 'WHOLESALE') return true;
  return defaultSwitches(t.businessType, t.sells)[key] ?? true;
}

/// Kinds no shop can choose yet: leaving one is for good, for now.
bool canChooseAgain(String type) => type != 'RESTAURANT' && type != 'SERVICES';

/// Whether two rows of the same shop would show different pages or names.
bool sameKind(Tenant a, Tenant b) =>
    a.knowsKinds == b.knowsKinds &&
    a.businessType == b.businessType &&
    a.sells == b.sells &&
    mapEquals(a.modules, b.modules);

/// "Shop, Grocery", "Van / wholesale".
String kindName(String type, String? sells) => switch (type) {
      'WHOLESALE' => 'Van / wholesale',
      'RESTAURANT' => 'Restaurant',
      'SERVICES' => 'Services',
      _ => kSells[sells] == null ? 'Shop' : 'Shop, ${kSells[sells]}',
    };

/// The words for a switch in the lists shown before a change.
List<String> switchNames(String key) => switch (key) {
      'vehicles' => ['Vehicles', 'My Route'],
      'manufacturing' => ['Manufacturing'],
      'payroll' => ['Payroll'],
      'inventory' => ['Inventory'],
      'supermarket' => ['Weighing-scale labels (used on the web)'],
      'automotive' => ['Parts catalog (used on the web)'],
      'kot' => ['Kitchen display (used on the web)'],
      'recipe_deduct' => ['Deduct ingredients (used on the web)'],
      'appointments' => ['Appointments (used on the web)'],
      _ => const [],
    };
