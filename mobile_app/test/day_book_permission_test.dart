// The Day Book's save / count / close controls show only to logins the
// server lets write it (can_write_daybook in
// supabase/migrations/20261128_daybook_writes_need_edit.sql).

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';

void main() {
  test('same answer as the server, role by role', () {
    for (final r in ['GLOBAL_ADMIN', 'OWNER', 'STAFF', 'SALES']) {
      expect(canWriteDayBook(roles: [r]), isTrue, reason: r);
    }
    for (final r in ['INVENTORY', 'DRIVER']) {
      expect(canWriteDayBook(roles: [r]), isFalse, reason: r);
    }
  });

  test('a custom login follows daybook.edit; view alone is not enough', () {
    expect(canWriteDayBook(roles: ['CUSTOM'], permissions: {'daybook': {'view': true, 'edit': true}}), isTrue);
    expect(canWriteDayBook(roles: ['CUSTOM'], permissions: {'daybook': {'view': true, 'edit': false}}), isFalse);
    expect(canWriteDayBook(roles: ['CUSTOM'], permissions: {'daybook': {'view': true}}), isFalse);
    expect(canWriteDayBook(roles: ['CUSTOM']), isFalse);
    expect(canWriteDayBook(roles: const []), isFalse);
  });
}
