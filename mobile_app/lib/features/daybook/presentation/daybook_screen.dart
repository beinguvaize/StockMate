import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;
import 'package:mobile_app/core/sync/bill_sender.dart' show billSenderProvider;
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart' show confirmBillsSentBeforeLeaving, LeaveReason;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart' show OfflineSalesBanner;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/late_cash.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_history_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

const _slate = Color(0xFF3B4552);
const _greenDeep = Color(0xFF17663A);
const _amberText = Color(0xFFB86A0A);
const _grey = Color(0xFF7A8088);
const _rule = Color(0xFFECEBE9);
const _mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const _dow = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _clockIcon = '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>';
const _calendarIcon =
    '<rect x="3" y="5" width="18" height="16" rx="3"/><path d="M3 10h18M8 3v4M16 3v4"/>';
const _reuseIcon =
    '<path d="M4 12a8 8 0 018-8 8 8 0 017 4M20 4v4h-4M20 12a8 8 0 01-15 4M4 20v-4"/>';
const _inIcon = '<path d="M12 5v14M6 13l6 6 6-6"/>';
const _outIcon = '<path d="M12 19V5M6 11l6-6 6 6"/>';

/// What the page says when a Day Book write did not come back as saved.
String dayBookFailureWords(Object e) {
  if (e is DayNotSaved) return e.words;
  if (dayAlreadyClosed(e)) {
    return 'This day is already closed. Nothing was changed.';
  }
  if (dayReadIsOld(e)) {
    return (e as PostgrestException).hint == 'OPENING_CHANGED'
        ? 'The opening balance changed since this page read it, so the day was not closed. '
            'Check the figures and close again.'
        : 'A bill, a payment, an expense or a cash count was saved while you were closing, '
            'so the day was not closed. Check the figures and press Close again.';
  }
  final r = classifyError(e);
  return switch (r.outcome) {
    ErrorOutcome.mayHaveSaved =>
      'Could not confirm it was saved. Press it again to check: it is saved only once. (${r.chip})',
    _ => '${plainMessage(r, noun: 'day', checkWhere: 'the Day Book')} (${r.chip})',
  };
}

String _iso(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

DateTime _parse(String iso) {
  final p = iso.split('-');
  return DateTime(int.parse(p[0]), int.parse(p[1]), int.parse(p[2]));
}

/// "Sun, 22 Nov 2026", or without the year for a dialog title.
String dayBookDateLabel(String iso, {bool year = true}) {
  final d = _parse(iso);
  return '${_dow[d.weekday - 1]}, ${d.day} ${_mon[d.month - 1]}${year ? ' ${d.year}' : ''}';
}

/// The opening offered, in words: (what to press, where it comes from).
(String, String) _carriedWords(CarriedOpening c) {
  final from = '${c.counted ? 'count' : 'closing'} on ${dayBookDateLabel(c.from)}';
  if (c.moved) return ('Use the cash carried forward', 'From the $from, plus every day since');
  return c.counted ? ('Use the last count', 'The $from') : ('Use the last closing', 'The $from');
}

String _dayShort(String iso) => dayBookDateLabel(iso, year: false);

String _clock(DateTime dt) {
  final l = dt.toLocal();
  final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
  return '$h:${l.minute.toString().padLeft(2, '0')} ${l.hour >= 12 ? 'pm' : 'am'}';
}

/// How the counted cash compares with the book: (words, colour, balanced).
(String, Color, bool) _countVerdict(double counted, double book) =>
    _differenceVerdict(addUp([counted, -book])); // in whole paise

(String, Color, bool) _differenceVerdict(double diff) {
  if (diff == 0) return ('Balanced · no difference', _greenDeep, true);
  return diff > 0
      ? ('Cash over · + ${dayBookMoney(diff)}', Bl.blue, false)
      : ('Cash short · ${dayBookMoney(-diff)}', Bl.redDeep, false);
}

/// "Day Book" (canvas): the cash drawer for one day. Opening, what came in,
/// what went out, the count at night, and the lock.
class DayBookScreen extends ConsumerStatefulWidget {
  const DayBookScreen({super.key});

  @override
  ConsumerState<DayBookScreen> createState() => _DayBookScreenState();
}

class _DayBookScreenState extends ConsumerState<DayBookScreen> {
  final _openingController = TextEditingController();
  final _physicalCashController = TextEditingController();
  bool _busy = false;
  bool _editingOpening = false;

  /// The date the count field was last filled for, so a saved count shows
  /// when a day opens but typing is never overwritten by a refresh.
  String? _countFor;
  /// The saved count the field was last given, '' for none.
  String _shownCount = '';

  /// The shop's day when this screen last chose a day: what "today" means
  /// while it stays open, so midnight does not switch days mid-count.
  String _today = todayIst();

  @override
  void initState() {
    super.initState();
    _physicalCashController.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _openingController.dispose();
    _physicalCashController.dispose();
    super.dispose();
  }

  void _setDate(String iso) {
    _editingOpening = false;
    _openingController.clear();
    _today = todayIst();
    ref.read(selectedDayBookDateProvider.notifier).state =
        iso == _today ? null : iso;
  }

  Future<void> _openHistory() async {
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => const DayBookHistoryScreen()));
    if (!mounted) return;
    // Picking today's row there is picking "today".
    final picked = ref.read(selectedDayBookDateProvider);
    if (picked == todayIst()) _setDate(picked!);
  }

  Future<void> _pickDate(String current) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _parse(current),
      firstDate: DateTime(2020),
      lastDate: pickerCap(_parse(current)),
      currentDate: shopNow(),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
              primary: Bl.ink, onPrimary: Bl.white, onSurface: Bl.ink),
        ),
        child: child!,
      ),
    );
    if (picked != null && mounted) _setDate(_iso(picked));
  }

  /// Runs one Day Book write. A failure may still have reached the server, so
  /// it never claims the write did not happen.
  Future<bool> _write(Future<void> Function() action) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      await action();
      return true;
    } catch (e) {
      debugPrint('[daybook] write failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(dayBookFailureWords(e)),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 8),
        ));
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Send now. What could not go is still named on the page, and it is said.
  Future<void> _sendHeld() async {
    var sent = false;
    try {
      sent = (await ref.read(billSenderProvider).flushNow()).notSent == 0;
    } catch (e) {
      debugPrint('[daybook] the held bills could not be sent: $e');
    }
    if (sent || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text(SyncStrings.notSentReason),
      behavior: SnackBarBehavior.floating,
    ));
  }

  Future<void> _saveOpening(String date, double amount) async {
    final ok = await _write(() => ref
        .read(daybookMutationsProvider.notifier)
        .saveOpening(date: date, amount: amount, seen: _seen(date)));
    if (ok && mounted) {
      _openingController.clear();
      setState(() => _editingOpening = false);
    }
  }

  /// What the server said the day on screen held; null while it is read again:
  /// this page's own last save would make it old.
  String? _seen(String date) {
    final day = ref.read(dayLedgerProvider(date));
    return day.isLoading ? null : day.valueOrNull?.stamp;
  }

  double? get _counted =>
      double.tryParse(_physicalCashController.text.trim());

  /// The day read again for a close; null when it could not be, or when an
  /// earlier try closed it, which it says.
  Future<DayToClose?> _readAgain(String date) async {
    if (_busy) return null;
    setState(() => _busy = true);
    try {
      final day = await ref.read(daybookMutationsProvider.notifier).readForClose(date);
      if (day == null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('This day is closed. Your first try was saved.'),
          behavior: SnackBarBehavior.floating,
        ));
      }
      return day;
    } catch (e) {
      debugPrint('[daybook] could not read the day again: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          key: const Key('day-not-read-again'),
          content: Text(e is DayNotSaved
              ? '$e'
              : 'This day could not be read again, so it was not closed. '
                  'Check your internet and close it again.'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 6),
        ));
      }
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _closeDay(String date) async {
    // The day's totals are the server's: with bills still waiting on this
    // phone (send_bills_mode) the owner is asked (sync-12). Not now keeps the
    // day open; Send now closes only once every bill is confirmed sent.
    if (!await confirmBillsSentBeforeLeaving(context, ref,
        reason: LeaveReason.closeDay)) {
      return;
    }
    if (!mounted) return;
    // The figures on the screen are from before the sending, and a bill can
    // have come in from another device: the day is read again, and those
    // figures are shown and saved.
    var day = await _readAgain(date);
    var changed = false;
    while (day != null && mounted && _onScreen(date)) {
      // What was typed is what gets recorded, saved or not: the dialog shows
      // the same verdict, so the owner sees it before locking.
      final count = _countToClose(day.ledger);
      if (await _askToLock(date, day, count.counted, changed: changed) != true || !mounted) return;
      // Read once more: something can have come in while the dialog was open.
      // Other figures than the ones shown are shown first, never saved unseen.
      final now = await _readAgain(date);
      if (now == null || !mounted || !_onScreen(date)) return;
      if (mapEquals(closingFigures(now.ledger), closingFigures(day.ledger)) &&
          _countToClose(now.ledger) == count &&
          now.refused == day.refused) {
        await _write(() => ref.read(daybookMutationsProvider.notifier).closeDay(
              date: date,
              ledger: now.ledger,
              physicalCash: count.counted,
              countCleared: count.cleared,
            ));
        return;
      }
      day = now;
      changed = true;
    }
  }

  /// Whether [date] is still the day shown: the count field is that day's.
  bool _onScreen(String date) => (ref.read(selectedDayBookDateProvider) ?? _today) == date;

  /// The count a close records, and whether a saved one was taken out.
  ({double? counted, bool cleared}) _countToClose(DayBookLedger ledger) {
    _fillCount(ledger);
    final counted = _counted;
    return (counted: counted, cleared: counted == null && _shownCount.isNotEmpty);
  }

  /// The count field shows the saved count, also one saved on another device,
  /// until someone types in it.
  void _fillCount(DayBookLedger ledger) {
    final saved = ledger.savedPhysicalCash;
    final text = saved == null
        ? ''
        : (saved == saved.roundToDouble()
            ? saved.toStringAsFixed(0)
            : saved.toStringAsFixed(2));
    final typed = _physicalCashController.text;
    if (_countFor != ledger.date ||
        text != _shownCount && (typed == _shownCount || _counted == saved)) {
      _physicalCashController.text = text;
      _shownCount = text;
    }
    _countFor = ledger.date;
  }

  Future<bool?> _askToLock(String date, DayToClose day, double? counted, {required bool changed}) {
    final ledger = day.ledger;
    final verdict =
        counted == null ? null : _countVerdict(counted, ledger.closingBal);
    return showBlCustomDialog<bool>(
      context: context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 48,
              height: 48,
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                  color: Color(0xFFFFF1DC), shape: BoxShape.circle),
              child: const BlIcon(BlIcons.lock, size: 22, color: _amberText),
            ),
          ),
          const SizedBox(height: 10),
          Text('Close ${dayBookDateLabel(date, year: false)}?',
              textAlign: TextAlign.center,
              style: Bl.tight(19, w: FontWeight.w700, ls: -0.02)),
          const SizedBox(height: 6),
          Text(
              'This locks the day. Entries for this date cannot be changed after.',
              textAlign: TextAlign.center,
              style: Bl.inter(13, c: _grey, h: 1.45)),
          Container(
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
                color: Bl.tile, borderRadius: BorderRadius.circular(12)),
            child: Column(
              children: [
                _kv('Closing balance', dayBookMoney(ledger.closingBal)),
                _kv(
                    'Cash count',
                    verdict == null
                        ? 'Not counted'
                        : verdict.$3
                            ? 'Balanced'
                            : verdict.$1.replaceFirst('Cash ', '').replaceFirst(' · ', ' '),
                    color: verdict == null ? Bl.body : verdict.$2),
              ],
            ),
          ),
          if (verdict != null && !verdict.$3) ...[
            const SizedBox(height: 8),
            Text('This difference will also be posted to the cash account.',
                textAlign: TextAlign.center,
                style: Bl.inter(12.5, c: _grey, h: 1.45)),
          ],
          for (final line in [
            if (changed) 'The figures changed while you were closing. Check them and lock again.',
            ?day.refused,
          ])
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(line,
                  textAlign: TextAlign.center,
                  style: Bl.inter(13, w: FontWeight.w500, c: _amberText, h: 1.45)),
            ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: BlButton('Cancel',
                    kind: BlButtonKind.soft,
                    onTap: () => Navigator.pop(ctx, false)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: BlButton('Lock day',
                    onTap: () => Navigator.pop(ctx, true)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static Widget _kv(String label, String value,
          {Color color = Bl.ink, bool muted = false, bool wrap = false}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Text(label,
                  maxLines: wrap ? null : 1,
                  overflow: wrap ? null : TextOverflow.ellipsis,
                  style: Bl.inter(muted ? 13 : 13.5,
                      w: FontWeight.w500,
                      c: muted ? const Color(0xFF9AA0A6) : Bl.body)),
            ),
            const SizedBox(width: 10),
            Text(value,
                style: muted
                    ? Bl.inter(13,
                        w: FontWeight.w500, c: const Color(0xFF9AA0A6))
                    : Bl.tight(14, w: FontWeight.w600, c: color)),
          ],
        ),
      );

  Widget _round(String icon, String label, VoidCallback? onTap) => Semantics(
        button: true,
        enabled: onTap != null,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Opacity(
            opacity: onTap == null ? 0.4 : 1,
            child: Container(
              width: 36,
              height: 36,
              alignment: Alignment.center,
              decoration:
                  const BoxDecoration(color: Bl.well, shape: BoxShape.circle),
              child: BlIcon(icon, size: 18),
            ),
          ),
        ),
      );

  // ── Start the day ─────────────────────────────────────────────────────────
  List<Widget> _openingForm(DayBookLedger ledger, String date) => [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(ledger.hasOpening ? 'Change it' : 'Start the day',
                  style: Bl.inter(13, w: FontWeight.w500, c: Bl.body)),
              const SizedBox(height: 6),
              Text('Opening cash',
                  style:
                      Bl.tight(36, w: FontWeight.w700, ls: -0.04, h: 1.05)),
              const SizedBox(height: 6),
              Text('How much cash was in the drawer at the start of the day?',
                  style: Bl.inter(13, c: _grey)),
            ],
          ),
        ),
        if (ledger.carried case final carried?) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
            child: Semantics(
              button: true,
              label:
                  '${_carriedWords(carried).$1}, ${dayBookMoney(carried.opening)}. ${_carriedWords(carried).$2}',
              excludeSemantics: true,
              child: BlTap(
                onTap: _busy
                    ? null
                    : () => _saveOpening(date, carried.opening),
                child: CustomPaint(
                  foregroundPainter: _DashedBorder(),
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                        color: const Color(0xFFFFF8EC),
                        borderRadius: BorderRadius.circular(16)),
                    child: Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                              color: Bl.brand,
                              borderRadius: BorderRadius.circular(12)),
                          child: const BlIcon(_reuseIcon,
                              size: 20, color: Bl.white),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(_carriedWords(carried).$1,
                                  style:
                                      Bl.tight(14.5, w: FontWeight.w600)),
                              const SizedBox(height: 1),
                              Text(_carriedWords(carried).$2,
                                  style: Bl.inter(12,
                                      c: const Color(0xFF7A6A4E))),
                            ],
                          ),
                        ),
                        Text(dayBookMoney(carried.opening),
                            style: Bl.tight(17,
                                w: FontWeight.w700, c: _amberText)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
            child: Row(
              children: [
                const Expanded(
                    child: Divider(height: 1, color: Color(0xFFE9E8E6))),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Text('or enter it',
                      style: Bl.inter(12, w: FontWeight.w500, c: Bl.mute)),
                ),
                const Expanded(
                    child: Divider(height: 1, color: Color(0xFFE9E8E6))),
              ],
            ),
          ),
        ],
        if (ledger.carriedWaits case final waits?)
          Container(
            margin: const EdgeInsets.fromLTRB(18, 16, 18, 0),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
                color: const Color(0xFFFFF8EC), borderRadius: BorderRadius.circular(16)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    'The cash carried forward is not shown. Of the days before, not on the server yet: $waits. '
                    '${ledger.carriedHeld
                        ? 'This phone keeps bills until you send them, and a change waits with its bill. Press Send now'
                        : 'Check your internet and try again'}, or count the drawer and enter it.',
                    style: Bl.inter(13, w: FontWeight.w500, c: _amberText, h: 1.45)),
                BlTap(
                  onTap: () async {
                    if (ledger.carriedHeld) await _sendHeld();
                    if (mounted) ref.invalidate(dayLedgerProvider(date));
                  },
                  child: _tapWords(ledger.carriedHeld ? SyncStrings.sendNow : 'Try again'),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 0),
          child: BlField(
            label: 'Opening balance',
            hint: '0',
            prefix: '₹',
            controller: _openingController,
            keyboardType:
                const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 0),
          child: BlButton('Save opening',
              loading: _busy,
              onTap: _busy
                  ? null
                  : () {
                      final v =
                          double.tryParse(_openingController.text.trim());
                      if (v != null) _saveOpening(date, v);
                    }),
        ),
        if (ledger.hasOpening)
          BlTap(
            onTap: () => setState(() => _editingOpening = false),
            child: Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Text('Keep ${dayBookMoney(ledger.openingBal)}',
                  textAlign: TextAlign.center,
                  style: Bl.tight(14.5, w: FontWeight.w600, c: Bl.ink3)),
            ),
          ),
      ];

  // ── The day ───────────────────────────────────────────────────────────────
  List<Widget> _summary(DayBookLedger ledger) {
    Widget cell(String label, String value, Color color, {bool first = false}) =>
        Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: first
                ? null
                : const BoxDecoration(
                    border: Border(left: BorderSide(color: _rule))),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: Bl.inter(11.5, w: FontWeight.w500, c: _grey)),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(value,
                      style: Bl.tight(15, w: FontWeight.w700, c: color)),
                ),
              ],
            ),
          ),
        );

    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(ledger.isDeficit ? 'Closing balance · short of cash' : 'Closing balance',
                style: Bl.inter(13, w: FontWeight.w500, c: Bl.body)),
            const SizedBox(height: 6),
            Text(
                ledger.isDeficit
                    ? '− ${dayBookMoney(-ledger.closingBal)}'
                    : dayBookMoney(ledger.closingBal),
                style: Bl.tight(36,
                    w: FontWeight.w700,
                    ls: -0.04,
                    h: 1.05,
                    c: ledger.isDeficit ? Bl.redDeep : Bl.ink)),
          ],
        ),
      ),
      Container(
        margin: const EdgeInsets.fromLTRB(18, 14, 18, 0),
        decoration: BoxDecoration(
            border: Border.all(color: _rule),
            borderRadius: BorderRadius.circular(14)),
        child: IntrinsicHeight(
          child: Row(
            children: [
              cell('Opening', dayBookMoney(ledger.openingBal), Bl.ink,
                  first: true),
              cell('Cash in', '+ ${dayBookMoney(ledger.cashIn)}', _greenDeep),
              cell('Cash out', '− ${dayBookMoney(ledger.cashOut)}', Bl.redDeep),
            ],
          ),
        ),
      ),
      if (ledger.lateCash != 0)
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _kv('Arrived after the close',
                  '${ledger.lateCash < 0 ? '−' : '+'} ${dayBookMoney(ledger.lateCash.abs())}',
                  color: ledger.lateCash < 0 ? Bl.redDeep : _greenDeep, wrap: true),
              Text(
                  lateWords(ledger, money: dayBookMoney, day: _dayShort),
                  style: Bl.inter(12, c: _grey)),
            ],
          ),
        ),
      if (ledger.isLocked)
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
          child: Row(
            children: [
              const BlIcon(BlIcons.lock, size: 15, color: _grey),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                    ledger.closedAt == null
                        ? 'Day closed and locked'
                        : 'Day closed and locked · ${_clock(ledger.closedAt!)}',
                    style: Bl.inter(12.5, w: FontWeight.w600, c: _grey)),
              ),
            ],
          ),
        )
      else
        Align(
          alignment: Alignment.centerLeft,
          child: BlTap(
            onTap: () => setState(() {
              _openingController.clear();
              _editingOpening = true;
            }),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 4),
              child: Text('Edit opening balance',
                  style:
                      Bl.inter(12.5, w: FontWeight.w600, c: _amberText)),
            ),
          ),
        ),
      BlGroupHeader('Cash receipts', trailing: dayBookMoney(ledger.cashIn)),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18),
        child: Column(
          children: [
            _kv('Cash sales', dayBookMoney(ledger.cashSales)),
            _kv('Cash collections', dayBookMoney(ledger.cashCollect)),
            _OtherCash('Other cash in', ledger.otherCashIn, ledger.otherIn),
            _kv('Bank / UPI sales · not in the drawer',
                dayBookMoney(ledger.bankSales),
                muted: true),
            _kv('Bank collections · not in the drawer',
                dayBookMoney(ledger.bankCollect),
                muted: true),
            _kv('Credit sales · not counted as cash',
                dayBookMoney(ledger.creditSales),
                muted: true),
          ],
        ),
      ),
      BlGroupHeader('Cash payments', trailing: dayBookMoney(ledger.cashOut)),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18),
        child: Column(
          children: [
            _kv('Expenses', dayBookMoney(ledger.totalExpenses)),
            _kv('Cash purchases', dayBookMoney(ledger.cashPurchPaid)),
            _kv('Bank purchases · not from the drawer',
                dayBookMoney(ledger.bankPurchPaid),
                muted: true),
            if (ledger.cashSupPay > 0)
              _kv('Paid to suppliers in cash', dayBookMoney(ledger.cashSupPay)),
            if (ledger.bankSupPay > 0)
              _kv('UPI / bank to suppliers · not from the drawer',
                  dayBookMoney(ledger.bankSupPay),
                  muted: true),
            _kv('Refunds paid in cash', dayBookMoney(ledger.cashRefunds)),
            _kv('UPI / bank refunds · not from the drawer',
                dayBookMoney(ledger.bankRefunds),
                muted: true),
            if (ledger.cashReversed > 0)
              _kv('Collections taken back', dayBookMoney(ledger.cashReversed)),
            _OtherCash('Other cash out', ledger.otherCashOut, ledger.otherOut),
            if (ledger.bankReversed > 0)
              _kv('UPI / bank collections taken back · not from the drawer',
                  dayBookMoney(ledger.bankReversed),
                  muted: true),
          ],
        ),
      ),
    ];
  }

  List<Widget> _count(DayBookLedger ledger, String date) {
    final counted = _counted;
    // Read again after a save: the closing shown is from before it.
    final reading = ref.read(dayLedgerProvider(date)).isLoading;
    // Not against a closing that may lack the late cash.
    final closed = ledger.closedRow?.closedVerdict(ledger.bookNow);
    final verdict = ledger.isLocked
        ? (closed?.difference == null ? null : _differenceVerdict(closed!.difference!))
        : counted == null || ledger.lateUnread
            ? null
            : _countVerdict(counted, ledger.closingBal);
    final saved = ledger.isLocked
        ? closed?.saved ?? false
        : counted != null &&
            ledger.savedPhysicalCash != null &&
            (counted - ledger.savedPhysicalCash!).abs() < 0.005;
    final tone = verdict?.$2 ?? Bl.body;
    final explained = counted == null || ledger.isLocked ? null
        : lateCountWords(addUp([counted, -ledger.closingBal]), ledger, money: dayBookMoney, day: _dayShort);
    return [
      const BlGroupHeader('Count your cash'),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18),
        child: Row(
          children: [
            Expanded(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                    color: Bl.tile, borderRadius: BorderRadius.circular(14)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Book says',
                        style: Bl.inter(11.5, w: FontWeight.w500, c: _grey)),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(dayBookMoney(ledger.closingBal),
                          style: Bl.tight(18, w: FontWeight.w700)),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                    color: Bl.white,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                        color: ledger.isLocked ? _rule : Bl.brand, width: 2)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('You counted',
                        style: Bl.inter(11.5, w: FontWeight.w500, c: _grey)),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Text('₹', style: Bl.tight(18, w: FontWeight.w700)),
                        Expanded(
                          child: TextField(
                            controller: _physicalCashController,
                            enabled: !ledger.isLocked,
                            keyboardType:
                                const TextInputType.numberWithOptions(
                                    decimal: true),
                            inputFormatters: [
                              FilteringTextInputFormatter.allow(
                                  RegExp(r'^\d*\.?\d{0,2}')),
                            ],
                            cursorColor: Bl.brand,
                            style: Bl.tight(18, w: FontWeight.w700),
                            decoration: InputDecoration(
                              isCollapsed: true,
                              filled: false,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              disabledBorder: InputBorder.none,
                              hintText: '0',
                              hintStyle: Bl.tight(18,
                                  w: FontWeight.w700, c: Bl.faint),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      Container(
        margin: const EdgeInsets.fromLTRB(18, 10, 18, 0),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        constraints: const BoxConstraints(minHeight: 42),
        decoration: BoxDecoration(
            color: verdict == null
                ? Bl.tile
                : verdict.$3
                    ? const Color(0xFFE3F5EA)
                    : verdict.$2 == Bl.blue
                        ? Bl.blueSoft
                        : Bl.redSoft,
            borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            if (verdict != null && verdict.$3) ...[
              BlIcon(BlIcons.check, size: 18, color: tone, stroke: 2.6),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Text(
                  verdict?.$1 ??
                      (ledger.isLocked
                          ? 'No cash count was saved for this day.'
                          : ledger.lateUnread
                              ? lateNoDifference
                              : 'Count the drawer and type the total.'),
                  style: verdict == null
                      ? Bl.inter(12.5, c: Bl.body)
                      : Bl.tight(13.5, w: FontWeight.w600, c: tone)),
            ),
            if (saved)
              Text('saved', style: Bl.inter(12, w: FontWeight.w500, c: tone))
            // Not on a day that is not completely read: the difference saved
            // would be against a short or long closing.
            else if (counted != null && !ledger.isLocked && !ledger.fromCache && !ledger.lateUnread)
              BlTap(
                onTap: _busy || reading
                    ? null
                    : () => _write(() => ref
                        .read(daybookMutationsProvider.notifier)
                        .savePhysicalCash(
                          date: date,
                          physical: counted,
                          closingBal: ledger.closingBal,
                          openingBal: ledger.openingBal,
                          seen: ledger.hasOpening ? null : _seen(date),
                        )),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 9),
                  child: Text(reading ? 'Reading the day…' : 'Save count',
                      style: Bl.tight(13, w: FontWeight.w700, c: tone)),
                ),
              ),
          ],
        ),
      ),
      if (closed?.closingWas case final was?)
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
          child: Text('Book balance was ${dayBookMoney(was)} when this day was closed',
              style: Bl.inter(12.5, c: Bl.body)),
        ),
      if (explained != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
          child: Text(explained, style: Bl.inter(12.5, c: Bl.body)),
        ),
    ];
  }

  List<Widget> _transactions(DayBookLedger ledger) {
    final net = ledger.cashIn - ledger.cashOut;
    final entries = ledger.entries.reversed.toList();
    return [
      BlGroupHeader('Transactions',
          trailing:
              '${entries.length} · ${net < 0 ? '−' : '+'} ${dayBookMoney(net.abs())}'),
      if (entries.isEmpty)
        const BlEmpty(
          icon: BlIcons.book,
          title: 'No transactions',
          message: 'Nothing recorded for this day',
        ),
      for (final e in entries) _entryRow(e),
    ];
  }

  Widget _entryRow(DayBookEntry e) {
    final credit = e.type == EntryType.creditSale;
    final income = e.type == EntryType.income;
    // Money paid back to a client: out, in slate, not red.
    final refund = e.type == EntryType.refund;
    final color = credit
        ? Bl.body
        : income
            ? _greenDeep
            : refund
                ? _slate
                : Bl.redDeep;
    final method = switch (e.method) {
      MethodKind.cash => 'Cash',
      MethodKind.bank => 'Bank',
      MethodKind.credit => 'Credit · not cash',
      MethodKind.other when e.methodLabel == 'LOAN_EMI' => 'Loan payment',
      MethodKind.other => e.methodLabel.isEmpty
          ? 'Other'
          : '${e.methodLabel[0]}${e.methodLabel.substring(1).toLowerCase()}',
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: Bl.sep))),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: credit
                    ? Bl.well
                    : income
                        ? const Color(0xFFE3F5EA)
                        : refund
                            ? const Color(0xFFEDEFF2)
                            : const Color(0xFFFDE2E2),
                shape: BoxShape.circle),
            child: BlIcon(
                credit
                    ? BlIcons.doc
                    : income
                        ? _inIcon
                        : _outIcon,
                size: 17,
                color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(e.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Bl.tight(14.5, w: FontWeight.w600)),
                    ),
                    if (e.voided) ...const [
                      SizedBox(width: 6),
                      BlPill('Voided', tone: BlPillTone.warn),
                    ],
                  ],
                ),
                const SizedBox(height: 1),
                Text(
                    [
                      _clock(e.createdAt),
                      method,
                      if ((e.note ?? '').trim().isNotEmpty) e.note!.trim(),
                    ].join(' · '),
                    // A voided line keeps its "Paid x of y" in view.
                    maxLines: e.voided ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: Bl.inter(12, c: _grey)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Text(
              '${credit ? '' : income ? '+ ' : '− '}${dayBookMoney(e.amount)}',
              style: Bl.tight(14.5, w: FontWeight.w600, c: color)),
        ],
      ),
    );
  }

  /// Reads the day again; says so meanwhile, as the old figures stay.
  Widget _tryAgain(String date, bool reading) => BlTap(
        onTap: reading ? null : () => ref.invalidate(dayLedgerProvider(date)),
        child: _tapWords(reading ? 'Reading the day…' : 'Try again'),
      );

  /// Words to press, with room for a finger (48 each way).
  static Widget _tapWords(String words) => ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 96, minHeight: 48),
        child: Align(
          alignment: Alignment.centerLeft,
          widthFactor: 1,
          heightFactor: 1,
          child: Text(words, style: Bl.tight(14, w: FontWeight.w600)),
        ),
      );

  Widget _notice(String title, String body, {Widget? tryAgain}) => Container(
        margin: const EdgeInsets.fromLTRB(18, 10, 18, 0),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
            color: Bl.amberSoft, borderRadius: BorderRadius.circular(12)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title,
                style: Bl.tight(13.5, w: FontWeight.w600, c: Bl.amberDeep)),
            const SizedBox(height: 2),
            Text(body,
                style: Bl.inter(12.5, c: const Color(0xFF7A6A4E), h: 1.45)),
            ?tryAgain,
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final selectedDate = ref.watch(selectedDayBookDateProvider) ?? _today;
    final ledgerAsync = ref.watch(dayLedgerProvider(selectedDate));
    final today = todayIst();
    final isFuture = selectedDate.compareTo(today) > 0;
    final ledger = ledgerAsync.valueOrNull;

    if (ledger != null && ledger.date == selectedDate) _fillCount(ledger);

    final showForm =
        ledger != null && !ledger.dayUnknown && !ledger.isLocked && (!ledger.hasOpening || _editingOpening);
    final canClose = ledger != null &&
        !ledger.dayUnknown &&
        !showForm &&
        !ledger.isLocked &&
        ledger.hasOpening &&
        !isFuture;

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            BlBackHeader(
              title: 'Day Book',
              trailing: BlRoundButton(_clockIcon,
                  label: 'Day Book history',
                  onTap: _openHistory),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
              child: Row(
                children: [
                  _round(BlIcons.back, 'Previous day',
                      () => _setDate(_iso(_parse(selectedDate).subtract(const Duration(days: 1))))),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Semantics(
                      button: true,
                      label:
                          '${dayBookDateLabel(selectedDate)}. Pick another day',
                      excludeSemantics: true,
                      child: BlTap(
                        onTap: () => _pickDate(selectedDate),
                        child: Container(
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          decoration: BoxDecoration(
                              color: Bl.well,
                              borderRadius: BorderRadius.circular(999)),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const BlIcon(_calendarIcon,
                                  size: 18, color: _grey),
                              const SizedBox(width: 8),
                              // Large text shrinks to the bar, never runs over it.
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(dayBookDateLabel(selectedDate),
                                      style:
                                          Bl.tight(13.5, w: FontWeight.w600)),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _round(
                      BlIcons.chevronRight,
                      'Next day',
                      selectedDate.compareTo(today) >= 0
                          ? null
                          : () => _setDate(_iso(_parse(selectedDate)
                              .add(const Duration(days: 1))))),
                ],
              ),
            ),
            Expanded(
              child: ledgerAsync.when(
                skipLoadingOnRefresh: true,
                skipLoadingOnReload: true,
                loading: () => const Center(
                    child: CircularProgressIndicator(
                        color: Bl.amber, strokeWidth: 2)),
                error: (e, _) => Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                        'Could not load this day. Check your internet and try again. ($e)',
                        textAlign: TextAlign.center,
                        style: Bl.inter(13.5, c: Bl.redDeep, h: 1.5)),
                  ),
                ),
                data: (ledger) => ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    // Say so when the day is coming from the local cache.
                    // Without this an offline day with nothing cached renders
                    // as a legitimate day of zero trade, and a cashier reading
                    // a blank ledger as a closed till would reconcile against
                    // nothing.
                    if (!ledger.refundsRead)
                      _notice('Refunds could not be read',
                          'Money paid back to clients today is not in these totals. Check your internet and open the day again before counting the till.'),
                    if (ledger.lateUnread)
                      _notice('Cash that arrived after the close could not be read',
                          'The closing may be without it. Check your internet and try again before counting the till.',
                          tryAgain: _tryAgain(selectedDate, ledgerAsync.isLoading)),
                    if (ledger.fromCache)
                      _notice('Showing the last synced data',
                          "Anything recorded since the last sync is missing, so these totals may be short. Don't reconcile the till against this."),
                    if (ledger.unsyncedEntries > 0)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const OfflineSalesBanner(),
                            const SizedBox(height: 4),
                            Text(
                                '${ledger.unsyncedEntries} entr${ledger.unsyncedEntries == 1 ? 'y' : 'ies'} '
                                'below ${ledger.unsyncedEntries == 1 ? 'is' : 'are'} on this phone only, not synced yet.',
                                style: Bl.inter(12, c: _grey)),
                          ],
                        ),
                      ),
                    if (ledger.dayUnknown)
                      _notice('Could not check this day',
                          'Its opening cash could not be read, so no balance is shown. Check your internet and open the day again.')
                    else if (showForm)
                      ..._openingForm(ledger, selectedDate)
                    else ...[
                      ..._summary(ledger),
                      if (ledger.hasOpening && !isFuture)
                        ..._count(ledger, selectedDate),
                    ],
                    ..._transactions(ledger),
                  ],
                ),
              ),
            ),
            // Closing is withheld on a cached day. Closing computes variance
            // as counted minus expected and posts that difference to the cash
            // account; on a short expected figure that writes a real
            // adjustment for money that never went missing, and the day locks
            // for good.
            if (canClose)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: ledger.lateUnread
                    ? Column(children: [
                        Text('This day cannot be closed until the cash that arrived after the close is read.',
                            textAlign: TextAlign.center,
                            style: Bl.inter(12.5, c: Bl.body, h: 1.45)),
                        _tryAgain(selectedDate, ledgerAsync.isLoading),
                      ])
                    : ledger.fromCache
                    ? Text(
                        'Reconnect to close this day. Closing locks it and records a cash difference, which needs the complete day.',
                        textAlign: TextAlign.center,
                        style: Bl.inter(12.5, c: Bl.body, h: 1.45))
                    : BlSlide('Slide to lock day',
                        enabled: !_busy,
                        onConfirmed: () => _closeDay(selectedDate)),
              ),
          ],
        ),
      ),
    );
  }
}

/// Dashed amber outline for the "use yesterday's closing" card.
class _DashedBorder extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Bl.brand
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(
          Offset.zero & size, const Radius.circular(16)));
    for (final m in path.computeMetrics()) {
      for (double d = 0; d < m.length; d += 9) {
        canvas.drawPath(m.extractPath(d, d + 5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// A line that opens to the entries it adds up, by name. Nothing without any.
class _OtherCash extends StatefulWidget {
  final String label;
  final double total;
  final List<DayBookEntry> lines;
  const _OtherCash(this.label, this.total, this.lines);

  @override
  State<_OtherCash> createState() => _OtherCashState();
}

class _OtherCashState extends State<_OtherCash> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    if (widget.lines.isEmpty) return const SizedBox.shrink();
    return Column(
      children: [
        Semantics(
          button: true,
          expanded: _open,
          child: BlTap(
            onTap: () => setState(() => _open = !_open),
            child: Row(
              children: [
                Expanded(
                    child: _DayBookScreenState._kv(
                        '${widget.label} (${widget.lines.length})', dayBookMoney(widget.total))),
                const SizedBox(width: 6),
                RotatedBox(
                    quarterTurns: _open ? 2 : 0,
                    child: const BlIcon(BlIcons.chevronDown, size: 13, color: _grey)),
              ],
            ),
          ),
        ),
        if (_open)
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.only(left: 12),
            decoration: const BoxDecoration(border: Border(left: BorderSide(color: _rule, width: 2))),
            child: Column(
              children: [
                for (final e in widget.lines)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(e.title, style: Bl.inter(13, c: Bl.body)),
                              if (e.note != null) Text(e.note!, style: Bl.inter(12, c: _grey)),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(dayBookMoney(e.amount), style: Bl.tight(13.5, w: FontWeight.w600)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
