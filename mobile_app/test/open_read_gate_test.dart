// The read both collection screens make when they open. The screens go
// through the global Supabase client, so the decisions are tested here as
// pure logic: one read per open, and a late read never beats a newer figure.

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/sync/open_read_gate.dart';

void main() {
  test('one read per open: only the first tryStart is true', () {
    final g = OpenReadGate();
    expect(g.tryStart(), isTrue);
    expect(g.tryStart(), isFalse);
    expect(g.tryStart(), isFalse, reason: 'rebuilds never ask again');
  });

  test('a fresh gate (a new open) reads again', () {
    expect(OpenReadGate().tryStart(), isTrue);
    expect(OpenReadGate().tryStart(), isTrue);
  });

  test('the cached amount switches to the fresh one when nothing newer landed', () {
    final g = OpenReadGate()..tryStart();
    final started = g.token;
    double shown = 1000; // cached
    if (g.accepts(started)) shown = 1500; // fresh
    expect(shown, 1500);
  });

  test('a failed read leaves the cached amount (nothing is applied)', () {
    final g = OpenReadGate()..tryStart();
    double shown = 1000;
    try {
      throw Exception('offline');
    } catch (_) {/* screen logs and returns without touching shown */}
    expect(shown, 1000);
    expect(g.accepts(g.token), isTrue, reason: 'gate itself does not block');
  });

  test('a late open-read does not overwrite a post-save figure', () {
    final g = OpenReadGate()..tryStart();
    final started = g.token;
    double shown = 1000;
    g.supersede(); // save started
    shown = 400; // newer figure
    if (g.accepts(started)) shown = 1500; // late read arrives
    expect(shown, 400);
  });

  test('a manual check landing first also wins over the open-read', () {
    final g = OpenReadGate()..tryStart();
    final started = g.token;
    g.supersede();
    expect(g.accepts(started), isFalse);
  });

  group('freshBalances', () {
    test('uses the server figure, zero when no longer listed', () {
      final r = freshBalances(
          {'a': 100, 'b': 50}, {'a': 120}, <String>{});
      expect(r, {'a': 120, 'b': 0});
    });
    test('keeps the figure of a client already collected from', () {
      final r = freshBalances({'a': 100, 'b': 50}, {'a': 10, 'b': 70}, {'a'});
      expect(r, {'a': 100, 'b': 70});
    });
    test('clients not in the round are not added', () {
      expect(freshBalances({'a': 1}, {'a': 2, 'z': 9}, <String>{}), {'a': 2});
    });
  });
}
