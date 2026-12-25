import 'dart:math';

// Ids the phone makes for rows on the server.
//
// Every id is `<PREFIX>-` and 16 upper-case hex digits: 64 bits from the
// operating system's secure random source, and no clock at all. The server's
// replay guards (process_sale, process_sales_return, settle_client_payment)
// read "this id already exists" as "this already landed", so an id that two
// phones or two shops can both draw silently drops the second one. The old
// clock ids (`CP-<milliseconds>`, `EXP-<ms>-<µs>`, `CRN-` + 6 base-36 chars)
// could. By the birthday bound a million ids collide with odds of about one
// in 36 million; a shop makes far fewer.
//
// Same shape as the SAL- and PUR- ids the phone already made (16 hex digits),
// but all 64 bits are random: the first 16 hex digits of a v4 UUID carry the
// fixed version digit '4', which leaves 60.
//
// The prefix stays so a person reading a list can tell a payment (CP-) from a
// return (CRN-). Ids made before this change keep their old shape and keep
// working: nothing on the phone or the server parses the part after the dash.

final Random _secure = Random.secure();

/// A new id: `<prefix>-` and 16 upper-case hex digits (64 random bits).
/// [random] is only for tests.
String newId(String prefix, {Random? random}) {
  final r = random ?? _secure;
  // nextInt accepts at most 2^32, so two 32-bit halves.
  final hi = r.nextInt(1 << 32).toRadixString(16).padLeft(8, '0');
  final lo = r.nextInt(1 << 32).toRadixString(16).padLeft(8, '0');
  return '$prefix-$hi$lo'.toUpperCase();
}

/// One id per user action, kept across retries.
///
/// A payment, a return or a van bill that failed with no clear answer may have
/// landed. When the person presses the button again for the SAME thing, the
/// phone must send the SAME id, so the server recognises the repeat instead of
/// recording it twice. Only when the action itself changes (another client,
/// another amount) is a new id drawn.
///
///     final id = _payId.forAction('$clientId|$amount|$method|$date');
///     final resend = _payId.sentBefore;
///     _payId.markSent();          // before the call: it may leave and land
///     ... call ...
///     _payId.done();              // confirmed: the next action gets a new id
class ActionId {
  ActionId(this.prefix, {Random? random}) : _random = random;

  /// An action whose id was made, and written down, before: [sent] when it has
  /// gone out already.
  ActionId.known(String id, {required bool sent})
      : prefix = id.split('-').first,
        _random = null,
        _id = id,
        _sent = sent,
        _known = true;

  final String prefix;
  final Random? _random;

  String? _id;
  String? _key;
  bool _sent = false;
  bool _known = false;

  /// The id for the action described by [key]. The same key gives the same id
  /// until [done]; a different key starts a new action with a new id.
  String forAction(String key) {
    if (_id == null || (_key != key && !_known)) {
      _id = newId(prefix, random: _random);
      _key = key;
      _sent = false;
    }
    return _id!;
  }

  /// The current id, if an action is open.
  String? get current => _id;

  /// True when the current id has already been sent at least once, so a
  /// "duplicate" answer means the earlier send landed.
  bool get sentBefore => _sent;

  /// Call just before the request goes out.
  void markSent() => _sent = true;

  /// The action is settled (recorded, or proved not recorded): the next one
  /// gets a fresh id.
  void done() {
    _id = null;
    _key = null;
    _sent = false;
    _known = false;
  }
}

/// What a `settle_client_payment` answer means for the person who pressed Pay.
enum SettleAnswer {
  /// The server recorded this payment now.
  recorded,

  /// The server already had this id from an earlier send of the same payment
  /// by this phone. Nothing new, nothing lost: say "already recorded".
  alreadyRecorded,

  /// The server already had this id, but this phone never sent it before. The
  /// id belongs to some other payment: this money was NOT recorded.
  notRecorded,
}

/// Reads the jsonb `settle_client_payment` returns. [resend] is whether this
/// phone had already sent this same id (see [ActionId.sentBefore]).
SettleAnswer readSettleAnswer(dynamic result, {required bool resend}) {
  final dup = result is Map && result['duplicate'] == true;
  if (!dup) return SettleAnswer.recorded;
  return resend ? SettleAnswer.alreadyRecorded : SettleAnswer.notRecorded;
}

/// Plain words for [SettleAnswer.notRecorded].
const String kSettleNotRecorded =
    'Not recorded. The server already had a payment with this number, so it '
    'did not save this one. Nothing was added. Please try again.';

/// Plain words for [SettleAnswer.alreadyRecorded].
const String kSettleAlreadyRecorded =
    'Already recorded. The earlier try reached the server; it was not added twice.';
