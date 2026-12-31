import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/main.dart' show databaseProvider;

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

/// A write refused because the day is already closed.
class DayAlreadyClosed implements Exception {
  const DayAlreadyClosed();
  @override
  String toString() => 'This day is already closed. Nothing was changed.';
}

/// A close refused because the opening is not the one its figures were made from.
class OpeningChanged extends DayAlreadyClosed {
  const OpeningChanged();
  @override
  String toString() =>
      'The opening cash of this day was changed. Nothing was saved. Check the figures and close it again.';
}

class DaybookMutations extends AsyncNotifier<void> {
  @override Future<void> build() async {}

  DaybookRepository get _repo => ref.read(daybookRepositoryProvider);

  /// The server's row for [date] before a write on it; a closed day is never
  /// written again. A read that fails stops the write.
  Future<DayBookRecord?> _openRow(String tenantId, String date) async {
    final row = await _repo.readDay(tenantId, date);
    if (row?.isClosed ?? false) throw const DayAlreadyClosed();
    return row;
  }

  Future<void> saveOpening({required String date, required double amount}) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) return;
    final existing = await _openRow(ctx.tenantId, date);
    await _repo.upsertDayBook(
      tenantId: ctx.tenantId, date: date, existingId: existing?.id,
      payload: {'opening_balance': amount},
    );
    ref.invalidate(dayBookListProvider);
  }

  Future<void> savePhysicalCash({
    required String date, required double physical,
    required double closingBal, required double openingBal,
  }) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) return;
    final existing = await _openRow(ctx.tenantId, date);
    final variance = ((physical - closingBal) * 100).round() / 100.0;
    await _repo.upsertDayBook(
      tenantId: ctx.tenantId, date: date, existingId: existing?.id,
      payload: {
        'opening_balance': openingBal,
        'physical_cash': physical,
        'variance': variance,
      },
    );
    ref.invalidate(dayBookListProvider);
  }

  /// The day as the server has it now, for a close. Throws when any part of it
  /// could not be read: figures of a saved copy never close a day.
  Future<DayBookLedger> readForClose(String date) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) throw StateError('no tenant');
    ref.invalidate(dayBookListProvider);
    ref.invalidate(dayLedgerProvider(date));
    final ledger = await ref.read(dayLedgerProvider(date).future);
    if (ledger.fromCache || ledger.dayUnknown) throw StateError('$date was not read in full');
    _sameOpening(await _openRow(ctx.tenantId, date), ledger);
    return ledger;
  }

  void _sameOpening(DayBookRecord? row, DayBookLedger ledger) {
    if (row != null && row.openingBalance != ledger.openingBal) throw const OpeningChanged();
  }

  Future<void> closeDay({
    required String date, required DayBookLedger ledger, double? physicalCash,
  }) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) return;
    final existing = await _openRow(ctx.tenantId, date);
    _sameOpening(existing, ledger);
    final payload = <String, dynamic>{
      'opening_balance': ledger.openingBal,
      'closing_balance': ledger.closingBal,
      'total_sales': addUp([ledger.cashSales, ledger.bankSales, ledger.creditSales]),
      'total_expenses': addUp([ledger.totalExpenses, ledger.totalPurchPaid]),
      'is_closed': true,
      'closed_at': DateTime.now().toUtc().toIso8601String(),
    };
    if (physicalCash != null) {
      payload['physical_cash'] = physicalCash;
      payload['variance'] = ((physicalCash - ledger.closingBal) * 100).round() / 100.0;
    }
    await _repo.upsertDayBook(
      tenantId: ctx.tenantId, date: date, existingId: existing?.id, payload: payload,
    );
    ref.invalidate(dayBookListProvider);
  }
}

final daybookMutationsProvider =
    AsyncNotifierProvider<DaybookMutations, void>(DaybookMutations.new);
