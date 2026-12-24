// Staff pickers read names only, and so does the phone's own copy.
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';

const _notKept = [
  'role', 'department', 'pay_type', 'salary', 'daily_rate', 'days_worked', 'amount_paid',
  'phone', 'email', 'bank_account', 'employment_type', 'joining_date', 'notes',
];

void main() {
  test("the phone's copy asks for names, from staff_names", () {
    final spec = mirrorSpecs.singleWhere((s) => s.table == 'employees');
    expect(spec.from, 'staff_names');
    expect(spec.cols, 'id,tenant_id,name,position,status,user_id,updated_at,deleted_at');
    for (final s in mirrorSpecs.where((s) => s.table != 'employees')) {
      expect(s.from, s.table);
    }
  });

  test('a row that carries more is stored without it', () async {
    final db = AppDatabase.connect(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.employees).insert(employeeFromServer({
      'id': 'E1', 'tenant_id': 'T1', 'name': 'Asha', 'position': 'Driver', 'status': 'ACTIVE', 'user_id': 'U1',
      for (final c in _notKept) c: const {'salary', 'daily_rate', 'days_worked', 'amount_paid'}.contains(c) ? 5 : 'x',
    }));
    final row = (await db.customSelect('SELECT * FROM employees').getSingle()).data;
    expect([row['name'], row['position'], row['status'], row['user_id']], ['Asha', 'Driver', 'ACTIVE', 'U1']);
    for (final c in _notKept) {
      expect(row[c], isNull, reason: c);
    }
  });

  test('an update of the app keeps the names and empties the other columns', () async {
    final file = File('${Directory.systemTemp.path}/staff_v9_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    addTearDown(() { if (file.existsSync()) file.deleteSync(); });
    var db = AppDatabase.connect(NativeDatabase(file));
    await db.into(db.employees).insert(EmployeesCompanion.insert(
        id: 'E1', tenantId: 'T1', name: const Value('Asha'), userId: const Value('U1'),
        salary: const Value(18000), bankAccount: const Value('BANK-0042-MARK'), phone: const Value('PHONE-MARK')));
    await db.customStatement('PRAGMA user_version = 9');
    await db.close();

    db = AppDatabase.connect(NativeDatabase(file));
    final row = (await db.customSelect('SELECT * FROM employees').getSingle()).data;
    expect([row['name'], row['user_id']], ['Asha', 'U1']);
    for (final c in _notKept) {
      expect(row[c], isNull, reason: c);
    }
    await db.close();
    expect(String.fromCharCodes(file.readAsBytesSync()), isNot(contains('BANK-0042-MARK')));
  });

  test('only the staff screens read the staff record', () {
    final readers = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') && f.readAsStringSync().contains("from('employees')")) f.path,
    ];
    expect(readers, isNotEmpty);
    expect(readers.where((p) => !p.startsWith('lib/features/hr/')), isEmpty);
  });
}
