/// What the Android back button should do on the main screen.
enum BackKind { goToTab, showExitHint, exit }

class BackDecision {
  const BackDecision._(this.kind, [this.tabId]);
  const BackDecision.goTo(String id) : this._(BackKind.goToTab, id);
  static const showExitHint = BackDecision._(BackKind.showExitHint);
  static const exit = BackDecision._(BackKind.exit);

  final BackKind kind;
  final String? tabId;
}

/// Tab-visit history for the main screen. Pure Dart, keyed by stable tab id
/// (never by index: tabs differ by role and plan).
///
/// The stack holds tabs the user LEFT, oldest first; the current tab is never
/// in it. Back pops the newest entry that is still visible.
class TabHistory {
  TabHistory({
    this.cap = 20,
    this.exitWindow = const Duration(seconds: 2),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final int cap;
  final Duration exitWindow;
  final DateTime Function() _now;

  final List<String> _stack = [];
  DateTime? _armedAt;

  List<String> get entries => List.unmodifiable(_stack);

  /// Call when the user moves from [from] to [to].
  void visit(String from, String to) {
    if (from == to) return; // no consecutive duplicates
    _armedAt = null;
    _stack.remove(from); // re-selected: move, don't repeat
    _stack.remove(to); // [to] is current now
    _stack.add(from);
    while (_stack.length > cap) {
      _stack.removeAt(0);
    }
  }

  /// Newest history entry that is visible and not [current], else null.
  String? _peek(String current, Iterable<String> visible) {
    for (var i = _stack.length - 1; i >= 0; i--) {
      final id = _stack[i];
      if (id != current && visible.contains(id)) return id;
    }
    return null;
  }

  /// True while a second back press would still count as "again".
  bool get exitArmed {
    final at = _armedAt;
    return at != null && _now().difference(at) < exitWindow;
  }

  /// True exactly when the next back press leaves the app (feeds `canPop`).
  bool willExit(String current, List<String> visible) =>
      _peek(current, visible) == null &&
      (visible.isEmpty || current == visible.first) &&
      exitArmed;

  /// Handles one back press. [visible] is in bar order; its first is home.
  BackDecision back(String current, List<String> visible) {
    final prev = _peek(current, visible);
    if (prev != null) {
      // Drop the entry we are going to, and anything newer that was skipped.
      _stack.removeRange(_stack.lastIndexOf(prev), _stack.length);
      _armedAt = null;
      return BackDecision.goTo(prev);
    }
    _stack.clear(); // only stale entries could be left
    if (visible.isNotEmpty && current != visible.first) {
      _armedAt = null;
      return BackDecision.goTo(visible.first);
    }
    if (exitArmed) return BackDecision.exit;
    _armedAt = _now();
    return BackDecision.showExitHint;
  }

  void disarm() => _armedAt = null;
}
