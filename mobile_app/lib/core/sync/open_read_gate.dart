/// Decides whether a read made when a collection screen opens may still
/// replace what the screen shows.
///
/// A screen makes exactly one such read per open ([tryStart] answers true once
/// per gate, and a gate lives as long as one screen state). If anything newer
/// than that read lands first (a manual "Check client", a save starting or
/// finishing), call [supersede]: the late open-read is then dropped by
/// [accepts] instead of overwriting a newer figure with an older one.
class OpenReadGate {
  bool _started = false;
  int _latest = 0;

  /// True the first time only. The caller makes its one read when this is true.
  /// Returns the token to give back to [accepts] via [token].
  bool tryStart() {
    if (_started) return false;
    _started = true;
    token = _latest;
    return true;
  }

  /// The sequence number the open-read started at.
  int token = 0;

  /// A newer figure arrived (or is about to): any read that began earlier is stale.
  void supersede() => _latest++;

  /// Whether the read that began at [started] may still be applied.
  bool accepts(int started) => started == _latest;
}

/// The balance of each not-yet-collected client, taken from a fresh read.
///
/// [current] maps client id to the balance now shown, [fresh] is what the
/// server just said (only clients with a balance above zero are listed, so a
/// client missing from it owes nothing now), and [collected] are clients this
/// round already took a payment from, whose figure is left alone because the
/// screen already subtracts what it collected.
Map<String, double> freshBalances(
  Map<String, double> current,
  Map<String, double> fresh,
  Set<String> collected,
) {
  final out = <String, double>{};
  current.forEach((id, shown) {
    out[id] = collected.contains(id) ? shown : (fresh[id] ?? 0);
  });
  return out;
}
