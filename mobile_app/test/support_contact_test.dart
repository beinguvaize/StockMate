import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/support/support_contact.dart';

void main() {
  test('the phone uses the web\'s one support contact (src/lib/support.js)', () {
    final src = File('../src/lib/support.js').readAsStringSync();
    expect(src, contains("SUPPORT_WHATSAPP = '$kSupportWhatsApp'"));
    expect(src, contains("SUPPORT_WHATSAPP_DISPLAY = '$kSupportWhatsAppDisplay'"));
    expect(src, contains("SUPPORT_NAME = '$kSupportName'"));
  });

  test('the link', () {
    expect(supportWhatsAppUri().toString(), 'https://wa.me/19029191716');
    expect(supportWhatsAppUri('a b').toString(), 'https://wa.me/19029191716?text=a%20b');
  });
}
