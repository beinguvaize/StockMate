import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/shop_list.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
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
    // A slow network is not waited for longer: the page then says what waits.
    send: () => ref.read(syncServiceProvider).sync(force: true)
        .timeout(const Duration(seconds: 20), onTimeout: () {}),
  );
});

/// The server refused the write because the day is closed.
bool dayAlreadyClosed(Object e) => e is PostgrestException && e.hint == 'DAY_CLOSED';

/// Refused because the opening or an entry of the day changed after it was read.
bool dayReadIsOld(Object e) =>
    e is PostgrestException && (e.hint == 'OPENING_CHANGED' || e.hint == 'DAY_CHANGED');

/// A write that was stopped, in the words the page shows.
class DayNotSaved implements Exception {
  const DayNotSaved(this.words);
  final String words;
  @override
  String toString() => words;
}

const _alreadyClosed = DayNotSaved('This day is already closed. Nothing was changed.');

/// The server refused a close: another device closed the day first.
const _closedElsewhere =
    DayNotSaved('This day was already closed on another device. Nothing was changed.');

/// The server refused an opening or a first count made from an old page.
const _changedSince = DayNotSaved('The day changed since this page read it, so nothing was saved. '
    'Check the figures and save again.');

/// A close got no answer, and asking again got none either.
const _notConfirmed = DayNotSaved('Could not confirm that the day was closed. '
    'Check your internet and close it again: it is closed only once.');

/// What a close is made from: the day as the server has it, and the line on
/// entries it refused.
typedef DayToClose = ({DayBookLedger ledger, String? refused});

/// The figures a close saves.
Map<String, double> closingFigures(DayBookLedger ledger) => {
      'p_opening': ledger.openingBal,
      'p_closing': ledger.closingBal,
      'p_total_sales': addUp([ledger.cashSales, ledger.bankSales, ledger.creditSales]),
      'p_total_expenses': addUp([ledger.totalExpenses, ledger.totalPurchPaid]),
    };

/// One request to save_day_book and the id it was sent with.
typedef _Try = ({Map<String, dynamic> request, String opId});

class DaybookMutations extends AsyncNotifier<void> {
  @override Future<void> build() async {}

  DaybookRepository get _repo => ref.read(daybookRepositoryProvider);

  /// The last request the server has not confirmed. The same request pressed
  /// again carries the same id, so it is written once; a changed one is new.
  _Try? _lastTry;

  /// A close whose answer was lost: it may have been saved.
  _Try? _lostClose;

  Future<void> _save(Map<String, dynamic> request) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) throw StateError('no shop is open');
    final full = {'p_tenant_id': ctx.tenantId, ...request};
    final again = _lastTry;
    final now = again != null && mapEquals(again.request, full)
        ? again
        : (request: full, opId: const Uuid().v4());
    _lastTry = now;
    final date = '${request['p_date']}';
    try {
      await _repo.saveDay(full, opId: now.opId);
      _lastTry = null;
      if (_lostClose?.opId == now.opId) _lostClose = null;
    } catch (e) {
      // Closed or changed on another device: the page must show it.
      if (dayAlreadyClosed(e) || dayReadIsOld(e)) _readAgain(date);
      if (dayReadIsOld(e) && request['p_action'] != 'CLOSE') {
        // Saved again before it is read, it would be of the same old page.
        if (ref.exists(dayLedgerProvider(date))) {
          await ref.read(dayLedgerProvider(date).future).then<void>((_) {}, onError: (_) {});
        }
        throw _changedSince;
      }
      if (request['p_action'] == 'CLOSE' && classifyError(e).outcome == ErrorOutcome.mayHaveSaved) {
        _lostClose = now;
      }
      rethrow;
    }
    _readAgain(date);
  }

  /// The list, and the day with its rows and its stamp.
  void _readAgain(String date) {
    ref.invalidate(dayBookListProvider);
    ref.invalidate(dayLedgerProvider(date));
  }

  /// [seen]: the stamp of the day as the page shows it, null when that is not
  /// known or is being read again. With it the server knows which late cash the
  /// opening was made without (20270316), and refuses one from an old page.
  Future<void> saveOpening({required String date, required double amount, String? seen}) =>
      _save({'p_action': 'OPENING', 'p_date': date, 'p_opening': amount, 'p_seen': ?seen});

  /// [seen] as with an opening, for a count that makes the day's row.
  Future<void> savePhysicalCash({
    required String date, required double physical,
    required double closingBal, required double openingBal, String? seen,
  }) =>
      _save({
        'p_action': 'COUNT', 'p_date': date, 'p_opening': openingBal,
        'p_closing': closingBal, 'p_physical': physical, 'p_seen': ?seen,
      });

  /// Whether the close whose answer was lost closed [date]. The day is closed
  /// by it or by another device; the same request sent again tells which, and
  /// writes nothing when it was saved.
  Future<bool> _lostCloseWasSaved(String tenantId, String date) async {
    final lost = _lostClose;
    if (lost == null || lost.request['p_tenant_id'] != tenantId || lost.request['p_date'] != date) {
      return false;
    }
    try {
      if (!((await _repo.readDay(tenantId, date))?.isClosed ?? false)) return false;
      await _repo.saveDay(lost.request, opId: lost.opId);
    } catch (e) {
      if (!dayAlreadyClosed(e)) throw _notConfirmed;
      _lostClose = null;
      return false;
    }
    _lostClose = null;
    _readAgain(date);
    return true;
  }

  /// The day as the server has it now, for a close; null when an earlier try to
  /// close it turns out to have been saved. What this phone still owes is sent
  /// first, whatever the send setting. Throws when a money entry could not be
  /// delivered, or any part of the day could not be read: figures of a saved
  /// copy never close a day.
  Future<DayToClose?> readForClose(String date) async {
    final ctx = await ref.read(tenantContextProvider.future);
    if (ctx == null) throw StateError('no tenant');
    if (await _lostCloseWasSaved(ctx.tenantId, date)) return null;
    if (await _repo.stillOwed(ctx.tenantId) != null) {
      await ref.read(syncServiceProvider).sync(force: true);
      final owed = await _repo.stillOwed(ctx.tenantId);
      if (owed != null) {
        throw DayNotSaved('Not on the server yet: $owed. The day was not closed. '
            'Check your internet and close it again.');
      }
    }
    _readAgain(date);
    final ledger = await ref.read(dayLedgerProvider(date).future);
    if (ledger.lateUnread) {
      // The page has Try again in place of the slide.
      throw const DayNotSaved('The cash that arrived after the close could not be read, so the day was not closed. '
          'Check your internet and press Try again.');
    }
    if (ledger.fromCache || ledger.dayUnknown || ledger.stamp == null) {
      throw StateError('$date was not read in full');
    }
    if (ledger.isLocked) throw _alreadyClosed;
    return (ledger: ledger, refused: await _repo.refusedEntries(ctx.tenantId, date, opening: ledger.openingBal));
  }

  /// Closes the day with the figures of [ledger]. The server refuses it when
  /// the opening, the count or an entry changed since [ledger] was read, and
  /// posts the counted difference to the cash book. [physicalCash] null uses
  /// the count saved on the day, unless [countCleared] says the person took it
  /// out.
  Future<void> closeDay({
    required String date, required DayBookLedger ledger, double? physicalCash,
    bool countCleared = false,
  }) async {
    try {
      await _save({
        'p_action': 'CLOSE', 'p_date': date, ...closingFigures(ledger),
        'p_physical': physicalCash, 'p_count_cleared': countCleared, 'p_seen': ledger.stamp,
      });
    } on PostgrestException catch (e) {
      if (dayAlreadyClosed(e)) throw _closedElsewhere;
      rethrow;
    }
  }
}

final daybookMutationsProvider =
    AsyncNotifierProvider<DaybookMutations, void>(DaybookMutations.new);
