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
