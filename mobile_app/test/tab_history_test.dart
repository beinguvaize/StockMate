import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/navigation/tab_history.dart';

void main() {
  late DateTime clock;
  late TabHistory h;
  const all = ['home', 'sales', 'inv', 'more'];

  setUp(() {
    clock = DateTime(2026, 11, 30, 9);
    h = TabHistory(now: () => clock);
  });

  test('back walks visited tabs in reverse order', () {
    h.visit('home', 'sales');
    h.visit('sales', 'inv');
    expect(h.back('inv', all).tabId, 'sales');
    expect(h.back('sales', all).tabId, 'home');
  });

  test('consecutive duplicates are not recorded', () {
    h.visit('home', 'home');
    h.visit('home', 'sales');
    h.visit('sales', 'sales');
    expect(h.entries, ['home']);
  });

  test('re-selected tab moves instead of repeating', () {
    h.visit('home', 'sales');
    h.visit('sales', 'inv');
    h.visit('inv', 'home');
    h.visit('home', 'sales');
    expect(h.entries, ['inv', 'home']);
  });

  test('no history and not on home falls back to home', () {
    final d = h.back('inv', all);
    expect(d.kind, BackKind.goToTab);
    expect(d.tabId, 'home');
  });

  test('on home with no history: hint first, exit on second press', () {
    expect(h.back('home', all).kind, BackKind.showExitHint);
    expect(h.willExit('home', all), isTrue);
    expect(h.back('home', all).kind, BackKind.exit);
  });

  test('second press after the window shows the hint again', () {
    h.back('home', all);
    clock = clock.add(const Duration(milliseconds: 2001));
    expect(h.willExit('home', all), isFalse);
    expect(h.back('home', all).kind, BackKind.showExitHint);
  });

  test('second press inside the window exits', () {
    h.back('home', all);
    clock = clock.add(const Duration(milliseconds: 1999));
    expect(h.willExit('home', all), isTrue);
  });

  test('visiting a tab disarms the exit', () {
    h.back('home', all);
    h.visit('home', 'sales');
    expect(h.exitArmed, isFalse);
  });

  test('willExit is false while history exists, even if armed', () {
    h.back('home', all);
    h.visit('home', 'sales');
    h.visit('sales', 'home');
    expect(h.willExit('home', all), isFalse);
  });

  test('entries for tabs no longer present are skipped', () {
    h.visit('home', 'sales');
    h.visit('sales', 'inv');
    h.visit('inv', 'more');
    const afterRoleChange = ['home', 'more'];
    expect(h.back('more', afterRoleChange).tabId, 'home');
  });

  test('only stale entries left: go home, history cleared', () {
    h.visit('sales', 'inv');
    const visible = ['home', 'inv'];
    expect(h.back('inv', visible).tabId, 'home');
    expect(h.entries, isEmpty);
  });

  test('home is the first visible tab, not a fixed id', () {
    const visible = ['sales', 'more'];
    expect(h.back('more', visible).tabId, 'sales');
    expect(h.back('sales', visible).kind, BackKind.showExitHint);
  });

  test('history is capped, dropping the oldest', () {
    final small = TabHistory(cap: 3, now: () => clock);
    for (var i = 0; i < 10; i++) {
      small.visit('t$i', 't${i + 1}');
    }
    expect(small.entries, ['t7', 't8', 't9']);
  });

  test('default cap is 20', () {
    for (var i = 0; i < 100; i++) {
      h.visit('t$i', 't${i + 1}');
    }
    expect(h.entries.length, 20);
  });

  test('empty visible list never exits on first press', () {
    expect(h.willExit('x', const []), isFalse);
    expect(h.back('x', const []).kind, BackKind.showExitHint);
  });
}
