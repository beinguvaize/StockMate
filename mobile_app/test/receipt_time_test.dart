import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/print/pos_receipt_pdf.dart';

/// This prints on a customer's receipt, so a wrong value leaves the shop on
/// paper. The 12-hour conversion has two ends that are easy to get wrong, and
/// a UTC timestamp printed raw would be hours out.
void main() {
  group('fmtReceiptTime', () {
    test('returns nothing when there is no timestamp', () {
      // '' not a dash: the caller joins date and time and drops empties, so a
      // bill without one prints the date alone rather than "12 Aug · —".
      expect(fmtReceiptTime(null), '');
    });

    test('prints a UTC timestamp in IST, whatever the phone zone', () {
      // Raw UTC would print 9:27 am on a bill rung up at 2:57 pm in Kerala.
      final utc = DateTime.utc(2026, 8, 10, 9, 27);
      expect(fmtReceiptTime(utc), '2:57 pm');
      // The same instant held as a device-local DateTime prints the same.
      expect(fmtReceiptTime(utc.toLocal()), '2:57 pm');
    });

    // The cases below are given as UTC instants; IST is UTC+5:30.
    test('midnight is 12 am, not 0 am', () {
      expect(fmtReceiptTime(DateTime.utc(2026, 8, 9, 18, 35)), '12:05 am');
    });

    test('noon is 12 pm, not 0 pm', () {
      expect(fmtReceiptTime(DateTime.utc(2026, 8, 10, 6, 30)), '12:00 pm');
    });

    test('afternoon wraps to 12-hour', () {
      expect(fmtReceiptTime(DateTime.utc(2026, 8, 10, 9, 27)), '2:57 pm');
      expect(fmtReceiptTime(DateTime.utc(2026, 8, 10, 17, 39)), '11:09 pm');
    });

    test('pads the minute, so 09:05 never reads as 9:5', () {
      expect(fmtReceiptTime(DateTime.utc(2026, 8, 10, 3, 35)), '9:05 am');
    });
  });
}
