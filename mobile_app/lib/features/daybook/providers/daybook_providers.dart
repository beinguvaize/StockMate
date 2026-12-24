import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/main.dart' show databaseProvider;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';

/// The day on screen; opens on the shop's day, which bills are dated by.
/// The day picked in the Day Book. Null is "today", so that a Day Book opened
/// again the next morning is on the new day.
final selectedDayBookDateProvider = StateProvider<String?>((ref) => null);

final physicalCashInputProvider = StateProvider.family<String, String>((ref, date) => '');

final daybookRepositoryProvider = Provider<DaybookRepository>((ref) {
  return DaybookRepository(supabase, ref.read(databaseProvider));
});

final dayBookListProvider = FutureProvider.autoDispose<List<DayBookRecord>>((ref) async {
  final ctx = await requireShop(ref, 'dayBookListProvider');
  return ref.read(daybookRepositoryProvider).fetchDayBookList(ctx.tenantId);
});

final dayLedgerProvider = FutureProvider.autoDispose
    .family<DayBookLedger, String>((ref, date) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) throw StateError('no tenant');
  final list = await ref.watch(dayBookListProvider.future);
  return ref.read(daybookRepositoryProvider).buildLedger(
    tenantId: ctx.tenantId, date: date, dayBookList: list,
  );
});

/// The server refused the write because the day is closed.
bool dayAlreadyClosed(Object e) => e is PostgrestException && e.hint == 'DAY_CLOSED';

class DaybookMutations extends AsyncNotifier<void> {
  @override Future<void> build() async {}

  DaybookRepository get _repo => ref.read(daybookRepositoryProvider);

  /// The last request the server has not confirmed. The same request pressed
  /// again carries the same id, so it is written once; a changed one is new.
  ({String key, String opId})? _lastTry;

  Future<void> _save(Map<String, dynamic> request) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) throw StateError('no shop is open');
    final full = {'p_tenant_id': ctx.tenantId, ...request};
    final key = jsonEncode(full);
    final again = _lastTry;
    final opId = again != null && again.key == key ? again.opId : const Uuid().v4();
    _lastTry = (key: key, opId: opId);
    try {
      await _repo.saveDay(full, opId: opId);
      _lastTry = null;
    } on PostgrestException catch (e) {
      // Closed on another device: the page must show it closed.
      if (dayAlreadyClosed(e)) ref.invalidate(dayBookListProvider);
      rethrow;
    }
    ref.invalidate(dayBookListProvider);
  }

  Future<void> saveOpening({required String date, required double amount}) =>
      _save({'p_action': 'OPENING', 'p_date': date, 'p_opening': amount});

  Future<void> savePhysicalCash({
    required String date, required double physical,
    required double closingBal, required double openingBal,
  }) =>
      _save({
        'p_action': 'COUNT', 'p_date': date, 'p_opening': openingBal,
        'p_closing': closingBal, 'p_physical': physical,
      });

  Future<void> closeDay({
    required String date, required DayBookLedger ledger, double? physicalCash,
  }) =>
      _save({
        'p_action': 'CLOSE', 'p_date': date, 'p_opening': ledger.openingBal,
        'p_closing': ledger.closingBal, 'p_physical': physicalCash,
        'p_total_sales': addUp([ledger.cashSales, ledger.bankSales, ledger.creditSales]),
        'p_total_expenses': addUp([ledger.totalExpenses, ledger.totalPurchPaid]),
      });
}

final daybookMutationsProvider =
    AsyncNotifierProvider<DaybookMutations, void>(DaybookMutations.new);
