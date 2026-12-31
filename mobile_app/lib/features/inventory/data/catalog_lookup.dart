// Barcode fill on Add Product: asks the catalog-lookup Edge Function what a
// barcode is, and works out what may go into the form. The web follows the
// same rules in the same words (src/lib/catalogLookup.js): change them together.
//
// Only ever name and category, only into an empty field, and never a save.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;

import 'package:mobile_app/core/supabase/client.dart';

const lookupTimeout = Duration(seconds: 10);
const lookupTypingPause = Duration(milliseconds: 700);

enum LookKind {
  nothing(''),
  looking('Looking up…'),
  found('Found'),
  part('Name found. Please pick a category.'),
  none('No details found. Please type them.'),
  fail('Could not look this up now. Type the details.'),
  dup('You already have a product with this barcode'),
  offline('No internet. Type the details.');

  const LookKind(this.words);
  final String words;
}

class CatalogItem {
  const CatalogItem({required this.name, this.brand, this.size, this.category, required this.source});

  /// Brand, name and pack size together, as it goes into the name field.
  final String name;
  final String? brand;
  final String? size;
  final String? category;
  final String source;

  static CatalogItem? fromJson(Object? json) {
    if (json is! Map) return null;
    String? text(String key) {
      final v = json[key];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    final name = text('display_name');
    if (name == null) return null;
    return CatalogItem(
      name: name,
      brand: text('brand'),
      size: text('pack_size'),
      category: text('category_label'),
      source: text('source_label') ?? 'Open Food Facts',
    );
  }
}

/// Sends one barcode and gives back what the function replied.
typedef CatalogAsk = Future<Object?> Function(String code);

/// What this phone knows of the function. [live]: it has answered, so the form
/// may promise a fill and say when one fails; kept on the phone. [missing]: it
/// was not there (404), and is not asked again until the app is next started.
enum CatalogServer { unknown, live, off, missing }

final catalogServerProvider =
    StateNotifierProvider<CatalogServerNotifier, CatalogServer>((_) => CatalogServerNotifier());

class CatalogServerNotifier extends StateNotifier<CatalogServer> {
  CatalogServerNotifier() : super(CatalogServer.unknown) {
    _load();
  }

  static const key = 'catalog_lookup_live';

  Future<void> _load() async {
    try {
      final live = (await SharedPreferences.getInstance()).getBool(key) ?? false;
      if (mounted && live && state == CatalogServer.unknown) state = CatalogServer.live;
    } catch (e) {
      debugPrint('[catalogLookup] not read: $e');
    }
  }

  Future<void> heard(CatalogServer now) async {
    if (!mounted || now == state) return;
    state = now;
    try {
      await (await SharedPreferences.getInstance()).setBool(key, now == CatalogServer.live);
    } catch (e) {
      debugPrint('[catalogLookup] not kept: $e');
    }
  }
}

/// The real one; a test puts its own here.
final catalogAskProvider = Provider<CatalogAsk>((_) =>
    (code) async => (await supabase.functions.invoke('catalog-lookup', body: {'barcode': code})).data);

/// [LookKind.found] with an item, or none / fail / nothing. Never throws.
/// "nothing": the function is not there (404), is switched off, or the code is
/// not one it looks up; the form then says nothing at all.
Future<(LookKind, CatalogItem?)> lookupBarcode(String code, CatalogAsk ask, {void Function(CatalogServer)? heard}) async {
  try {
    final data = await ask(code).timeout(lookupTimeout);
    final status = data is Map ? data['status'] : null;
    switch (status) {
      case 'off':
        heard?.call(CatalogServer.off);
        return (LookKind.nothing, null);
      case 'not_eligible':
        return (LookKind.nothing, null);
      case 'not_found':
        heard?.call(CatalogServer.live);
        return (LookKind.none, null);
      case 'try_later' || 'limit':
        heard?.call(CatalogServer.live);
        return (LookKind.fail, null);
      case 'found':
        final item = CatalogItem.fromJson((data as Map)['item']);
        if (item != null) {
          heard?.call(CatalogServer.live);
          return (LookKind.found, item);
        }
    }
    debugPrint('[catalogLookup] not understood: $status');
  } on FunctionException catch (e) {
    if (e.status == 404) {
      heard?.call(CatalogServer.missing);
      return (LookKind.nothing, null);
    }
    debugPrint('[catalogLookup] HTTP ${e.status}');
  } catch (e) {
    debugPrint('[catalogLookup] no answer: $e');
  }
  return (LookKind.fail, null);
}

String _squash(String s) => s
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), ' ')
    .trim();

String _singular(String s) => _squash(s)
    .split(' ')
    .map((w) => w.length <= 3
        ? w
        : w
            .replaceFirst(RegExp(r'ies$'), 'y')
            .replaceFirstMapped(RegExp(r'([^s])s$'), (m) => m[1]!))
    .join(' ');

/// The shop's own spelling of a category ("oils" for our "Oil"), or null.
String? shopCategory(String? label, Iterable<String> own) {
  if (label == null) return null;
  for (final c in own) {
    if (_singular(c) == _singular(label)) return c;
  }
  return null;
}

/// [barcode] is the one on [existing], however the leading 0 was written.
bool sameBarcode(String barcode, String? existing) {
  final text = barcode.trim();
  if (text.isEmpty || (existing ?? '').isEmpty) return false;
  if (text == existing) return true;
  final digits = RegExp(r'^0?(\d{12})$').firstMatch(text)?[1];
  return digits != null && (existing == digits || existing == '0$digits');
}
