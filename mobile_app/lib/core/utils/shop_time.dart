/// The phone's clock. A test sets it to a fixed instant.
DateTime Function() phoneNow = DateTime.now;

/// [now] on the shop's clock (India), whatever time zone the phone is set to.
/// Bills are dated by this day on the server and on the web.
DateTime shopNow([DateTime? now]) {
  final i = (now ?? phoneNow())
      .toUtc()
      .add(const Duration(hours: 5, minutes: 30));
  return DateTime(i.year, i.month, i.day, i.hour, i.minute, i.second);
}

/// A date picker's last day: the shop's day, or the day it opens on when that
/// is later (the picker cannot open past its cap).
DateTime pickerCap(DateTime shown) {
  final now = shopNow();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(shown.year, shown.month, shown.day);
  return day.isAfter(today) ? day : today;
}

/// The day of a bill's stored date: 'YYYY-MM-DD' as written, a value with a
/// time zone on the shop's clock. Null when it cannot be read.
DateTime? billDay(String? stored) {
  final d = DateTime.tryParse(stored ?? '');
  if (d == null) return null;
  final day = d.isUtc ? shopNow(d) : d;
  return DateTime(day.year, day.month, day.day);
}
