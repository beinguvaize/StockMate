import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/sales/data/receipt_move_line.dart';

// Same answers and words as the web (receiptMoveLine.test.js). Made-up figures.
void main() {
  test('all of it to the advance', () {
    expect(
        receiptMoveLine({'receipt_moved': 450, 'moved_to': [], 'advance_change': 450},
            clientName: 'Client One'),
        "₹450 of client receipt money no longer fits this bill: it is now Client One's advance.");
  });
  test('to another open bill and the rest to the advance', () {
    expect(
        receiptMoveLine({
          'receipt_moved': 450,
          'moved_to': [
            {'sale_id': 'SAL-0007', 'amount': 400}
          ],
          'advance_change': 50,
        }, clientName: 'Client One'),
        "₹450 of client receipt money no longer fits this bill: ₹400 went to Bill #0007 and ₹50 is now Client One's advance.");
  });
  test('all of it to one other bill; strings as the server sends them', () {
    expect(
        receiptMoveLine({
          'receipt_moved': '200.00',
          'moved_to': [
            {'sale_id': 'SAL-A2', 'amount': '200.00'}
          ],
          'advance_change': '0.00',
        }),
        '₹200 of client receipt money no longer fits this bill: it went to Bill #A2.');
  });
  test('nothing moved, or no answer: no line', () {
    expect(receiptMoveLine({'receipt_moved': '0.00', 'moved_to': [], 'advance_change': '0.00'}), isNull);
    expect(receiptMoveLine(null), isNull);
  });

  test('till money cut: the line says how much goes back', () {
    expect(ownReducedLine({'own_reduced': '50.00'}), contains('goes back to the customer.'));
    expect(ownReducedLine({'own_reduced': '0.00'}), isNull);
    expect(ownReducedLine({'own_reduced': null}), isNull);
    expect(ownReducedLine(null), isNull);
  });

  test('receipt money filled past the typed paid', () {
    expect(receiptFilledLine({'receipt_filled': '50.00'}, clientName: 'Client One'),
        contains("of Client One's receipt money was put on this bill."));
    expect(receiptFilledLine({'receipt_filled': '0.00'}), isNull);
    expect(receiptFilledLine(null), isNull);
  });
}
