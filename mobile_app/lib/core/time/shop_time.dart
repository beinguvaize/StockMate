/// Shop time: every shop is in India, so "today", "this hour" and the clock
/// printed on a bill are Indian time (IST, UTC+5:30) whatever time zone the
/// phone is set to. India has no daylight saving, so a fixed offset is exact.
///
/// The DateTimes returned by [shopNow] and [toShopTime] carry IST wall-clock
/// fields (year, month, day, hour, minute). Read those fields; do not compare
/// them as instants with other DateTimes or send them to the server. Pure
/// instants (timestamps sent to the server, durations, "4 min ago") keep using
/// DateTime.now().
library;

import 'package:flutter/foundation.dart';

/// IST is UTC+5:30 all year.
const Duration kShopUtcOffset = Duration(hours: 5, minutes: 30);

DateTime Function() _clock = DateTime.now;

/// Replaces the clock [shopNow] reads, for tests. Pass null to restore.
@visibleForTesting
set shopClock(DateTime Function()? clock) => _clock = clock ?? DateTime.now;

/// The IST wall-clock reading of instant [t], whatever zone [t] is in.
DateTime toShopTime(DateTime t) => t.toUtc().add(kShopUtcOffset);

/// The current IST wall-clock time.
DateTime shopNow() => toShopTime(_clock());

/// The IST calendar day as a date-only DateTime (midnight, device-flagged),
/// the same value DateTime.parse gives for a 'YYYY-MM-DD' business date, so
/// it compares and subtracts cleanly against those.
DateTime shopTodayDate([DateTime? now]) {
  final n = toShopTime(now ?? _clock());
  return DateTime(n.year, n.month, n.day);
}

/// Today's IST date as 'YYYY-MM-DD'.
String shopToday([DateTime? now]) => shopYmd(toShopTime(now ?? _clock()));

/// 'YYYY-MM-DD' of the wall-clock fields of [d] (no zone conversion).
String shopYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}'
    '-${d.day.toString().padLeft(2, '0')}';
