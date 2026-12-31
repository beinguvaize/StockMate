/// Indian-format amount in words, as printed on the phone's own A4 invoice.
String amountInWords(double n) {
  // Split the figure as it is printed beside the words: rounding the fraction
  // by itself gave "One Hundred Paise" for 10.999.
  final shown = n.abs().toStringAsFixed(2).split('.');
  final i = int.parse(shown[0]);
  final p = int.parse(shown[1]);
  if (i == 0 && p == 0) return 'Zero Rupees Only';
  final main = _intToWords(i);
  final paise = p > 0 ? ' and ${_intToWords(p)} Paise' : '';
  return 'Rupees $main$paise Only';
}

String _intToWords(int n) {
  if (n == 0) return 'Zero';
  const ones = ['', 'One', 'Two', 'Three', 'Four', 'Five', 'Six', 'Seven', 'Eight', 'Nine',
      'Ten', 'Eleven', 'Twelve', 'Thirteen', 'Fourteen', 'Fifteen', 'Sixteen',
      'Seventeen', 'Eighteen', 'Nineteen'];
  const tens = ['', '', 'Twenty', 'Thirty', 'Forty', 'Fifty', 'Sixty', 'Seventy', 'Eighty', 'Ninety'];

  String twoDigits(int x) {
    if (x < 20) return ones[x];
    final t = x ~/ 10;
    final o = x % 10;
    return o == 0 ? tens[t] : '${tens[t]} ${ones[o]}';
  }

  String threeDigits(int x) {
    final h = x ~/ 100;
    final r = x % 100;
    String s = '';
    if (h > 0) s = '${ones[h]} Hundred';
    if (r > 0) s = s.isEmpty ? twoDigits(r) : '$s ${twoDigits(r)}';
    return s;
  }

  final crore = n ~/ 10000000;
  final lakh = (n % 10000000) ~/ 100000;
  final thousand = (n % 100000) ~/ 1000;
  final rest = n % 1000;

  final parts = <String>[];
  if (crore > 0) parts.add('${threeDigits(crore)} Crore');
  if (lakh > 0) parts.add('${threeDigits(lakh)} Lakh');
  if (thousand > 0) parts.add('${threeDigits(thousand)} Thousand');
  if (rest > 0) parts.add(threeDigits(rest));
  return parts.join(' ');
}
