import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/accounts/presentation/providers/accounts_provider.dart';
import 'package:mobile_app/features/hr/data/models/employee.dart';
import 'package:mobile_app/features/hr/data/pay_run.dart';
import 'package:mobile_app/features/hr/data/staff_advances.dart';
import 'package:mobile_app/features/hr/presentation/providers/hr_provider.dart';
import 'package:mobile_app/features/hr/presentation/widgets/hr_widgets.dart';
import 'package:uuid/uuid.dart';

/// Staff advances (canvas hr-adv-03 … hr-adv-11, hr-adv-16 … hr-adv-18).
///
/// Every figure is the server's. Writes go through the database functions
/// and need a connection: they are never queued, because an advance moves
/// money out of a till or account the moment it is given.

const _grey = Color(0xFF7A8088);
const _greenDeep = Color(0xFF17663A);

const offlineAdvanceText =
    'Advances need a connection: they move money now, so they are not saved '
    'for later. Nothing was saved. Connect and try again.';

bool isOffline(WidgetRef ref) =>
    ref.read(connectivityProvider).valueOrNull == ConnectivityResult.none;

/// The words for a failed advance write. A refusal names the server's reason
/// (nothing was saved); a lost reply may have saved, and says so.
String advanceFailText(Object e, {required String refusedLead}) {
  final o = advanceWriteOutcome(e);
  return o.refused
      ? '$refusedLead ${o.reason}'
      : 'May have saved: the reply was lost. Check again before anything '
            'else; sliding again cannot save it twice. (${o.reason})';
}

String firstName(Employee e) {
  final n = (e.name ?? '').trim();
  if (n.isEmpty) return 'them';
  return n.split(RegExp(r'\s+')).first;
}

/// Accounts money can leave from or come into: cash, bank, UPI.
List<AccountModel> moneyAccounts(List<AccountModel> all) =>
    all.where((a) => const ['CASH', 'BANK', 'UPI'].contains(a.type)).toList();

String accountTypeLabel(String t) => switch (t) {
  'CASH' => 'Cash',
  'BANK' => 'Bank',
  'UPI' => 'UPI',
  _ => t,
};

String accountName(List<AccountModel> all, String? id) {
  for (final a in all) {
    if (a.id == id) return a.name;
  }
  return 'Account';
}

String _cap(String s) =>
    s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';

/// '18 Nov, 6:15 pm' when it was recorded on the day it was given, else the
/// day it was given.
String givenLabel(StaffAdvance a) {
  final at = DateTime.tryParse(a.createdAt ?? '')?.toLocal();
  if (at != null && isoDay(at) == a.givenOn) return shortStamp(a.createdAt);
  return shortDay(a.givenOn, year: true);
}

String _digits(num v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : '$v';

// ── Advances (one employee) ────────────────────────────────────────────────

class AdvancesScreen extends ConsumerWidget {
  final Employee employee;
  const AdvancesScreen({super.key, required this.employee});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(employeeAdvancesProvider(employee.id));
    final accounts =
        ref.watch(accountsProvider).valueOrNull ?? const <AccountModel>[];
    final data = async.valueOrNull;
    final bal = data?.balance;
    final open = data?.open ?? const <StaffAdvance>[];
    final dash = async.isLoading ? '…' : '—';

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            BlBackHeader(
              title: 'Advances',
              subtitle: '${employee.name ?? 'Employee'} · ${employee.jobTitle}',
            ),
            Expanded(
              child: RefreshIndicator(
                color: Bl.ink,
                onRefresh: () async {
                  invalidateAdvances(ref, employee.id);
                  await ref
                      .read(employeeAdvancesProvider(employee.id).future)
                      .catchError((_) => const EmployeeAdvances());
                },
                child: ListView(
                  padding: const EdgeInsets.only(bottom: 20),
                  children: [
                    if (async.hasError && data == null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                        child: PayError(
                          'Could not load advances. They need a connection. (${payrollError(async.error!)})',
                        ),
                      )
                    else if (data != null &&
                        data.advances.isEmpty &&
                        data.history.isEmpty)
                      _Empty(employee: employee)
                    else ...[
                      PayHero(
                        label: 'Advance outstanding',
                        figure: bal == null
                            ? (data == null ? dash : Money.inr(0))
                            : Money.inr(bal.outstanding),
                        stats: [
                          (
                            value: bal == null ? dash : Money.inr(bal.given),
                            label: 'Given',
                            color: null,
                          ),
                          (
                            value: bal == null
                                ? dash
                                : Money.inr(bal.recovered),
                            label: 'Taken from pay',
                            color: _greenDeep,
                          ),
                          (
                            value: bal == null
                                ? dash
                                : Money.inr(bal.duePerRun),
                            label: 'Each pay run',
                            color: null,
                          ),
                        ],
                      ),
                      BlGroupHeader(
                        'Open advances',
                        trailing: '${open.length}',
                      ),
                      if (data != null && open.isEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 4, 18, 6),
                          child: Text(
                            'Nothing is owed right now.',
                            style: Bl.inter(13),
                          ),
                        ),
                      for (final a in open)
                        _AdvanceRow(
                          employee: employee,
                          advance: a,
                          accounts: accounts,
                        ),
                      if ((data?.history ?? const []).isNotEmpty) ...[
                        const BlGroupHeader('History'),
                        for (final row in historyRows(data!, accounts)) row,
                      ],
                    ],
                  ],
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: Bl.sep)),
              ),
              child: BlButton(
                'Give advance',
                leading: const BlIcon(BlIcons.plus, size: 16, color: Bl.white),
                onTap: data == null
                    ? null
                    : () => showGiveAdvanceSheet(
                        context,
                        employee: employee,
                        current: data,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  final Employee employee;
  const _Empty({required this.employee});

  @override
  Widget build(BuildContext context) => BlEmpty(
    icon: BlIcons.cash,
    title: 'No advances',
    message:
        'Money you give ${firstName(employee)} ahead of pay shows here. It is taken back from pay runs, a little each time.',
  );
}

class _AdvanceRow extends StatelessWidget {
  final Employee employee;
  final StaffAdvance advance;
  final List<AccountModel> accounts;
  const _AdvanceRow({
    required this.employee,
    required this.advance,
    required this.accounts,
  });

  @override
  Widget build(BuildContext context) {
    final a = advance;
    return Semantics(
      button: true,
      label:
          '${a.title}, ${Money.inr(a.outstanding)} left of ${Money.inr(a.amount)}',
      excludeSemantics: true,
      child: BlTap(
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) =>
                AdvanceDetailScreen(employee: employee, advanceId: a.id),
          ),
        ),
        child: Container(
          margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: Bl.tile,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          a.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Bl.tight(14.5, w: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${shortDay(a.givenOn)} · ${accountName(accounts, a.accountId)}',
                          style: Bl.inter(12, c: _grey),
                        ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        Money.inr(a.outstanding),
                        style: Bl.tight(15.5, w: FontWeight.w700),
                      ),
                      Text(
                        'left of ${Money.inr(a.amount)}',
                        style: Bl.inter(11.5, c: _grey),
                      ),
                    ],
                  ),
                  const SizedBox(width: 4),
                  const BlIcon(BlIcons.chevronRight, size: 16, color: Bl.faint),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${Money.inr(a.takenBack)} taken back',
                      style: Bl.inter(12, w: FontWeight.w500, c: _greenDeep),
                    ),
                  ),
                  Text(
                    a.recoveryPerRun > 0
                        ? '${Money.inr(a.recoveryPerRun)} each pay run'
                        : 'Not taken from pay',
                    style: Bl.inter(12, c: _grey),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The History list: one row per event, a pay run's take-backs from several
/// advances on one row ("₹500 + ₹1,000").
List<Widget> historyRows(EmployeeAdvances data, List<AccountModel> accounts) {
  final rows = <Widget>[];
  final seenRuns = <String>{};
  for (final e in data.history) {
    if (e.event == 'RECOVERY' && e.payrollId != null) {
      if (!seenRuns.add(e.payrollId!)) continue;
      final same =
          data.history
              .where((x) => x.event == 'RECOVERY' && x.payrollId == e.payrollId)
              .toList()
            ..sort(
              (a, b) =>
                  (a.advanceGivenOn ?? '').compareTo(b.advanceGivenOn ?? ''),
            );
      final total = same.fold<double>(0, (t, x) => t + x.amount);
      rows.add(
        _HistoryRow(
          title: eventTitle(e),
          sub: [
            shortStamp(e.recordedAt),
            if (same.length > 1)
              same.map((x) => Money.inr(x.amount)).join(' + '),
          ].where((s) => s.isNotEmpty).join(' · '),
          amount: '− ${Money.inr(total)}',
          color: _greenDeep,
        ),
      );
      continue;
    }
    final adv = data.byId(e.advanceId);
    rows.add(
      _HistoryRow(
        title: eventTitle(
          e,
          advanceTitle:
              adv?.title ?? (e.note?.trim().isEmpty ?? true ? null : e.note),
        ),
        sub: [
          shortStamp(e.recordedAt),
          if (e.accountId != null) accountName(accounts, e.accountId),
        ].where((s) => s.isNotEmpty).join(' · '),
        amount: switch (e.event) {
          'GIVEN' => Money.inr(e.amount),
          'CANCELLED' => '+ ${Money.inr(e.amount)} back',
          _ => '− ${Money.inr(e.amount)}',
        },
        color: e.event == 'GIVEN'
            ? Bl.ink
            : e.event == 'CANCELLED'
            ? _grey
            : _greenDeep,
      ),
    );
  }
  return rows;
}

class _HistoryRow extends StatelessWidget {
  final String title;
  final String sub;
  final String amount;
  final Color color;
  const _HistoryRow({
    required this.title,
    required this.sub,
    required this.amount,
    required this.color,
  });

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(18, 10, 18, 10),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: Bl.sep)),
    ),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Bl.tight(14, w: FontWeight.w600)),
              if (sub.isNotEmpty) ...[
                const SizedBox(height: 1),
                Text(sub, style: Bl.inter(12, c: _grey)),
              ],
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          amount,
          style: Bl.tight(14, w: FontWeight.w600, c: color),
        ),
      ],
    ),
  );
}

// ── Give advance (option A: one sheet) ─────────────────────────────────────

Future<void> showGiveAdvanceSheet(
  BuildContext context, {
  required Employee employee,
  required EmployeeAdvances current,
}) => showBlSheet<void>(
  context: context,
  builder: (_) => _GiveAdvanceSheet(employee: employee, current: current),
);

class _GiveAdvanceSheet extends ConsumerStatefulWidget {
  final Employee employee;
  final EmployeeAdvances current;
  const _GiveAdvanceSheet({required this.employee, required this.current});

  @override
  ConsumerState<_GiveAdvanceSheet> createState() => _GiveAdvanceSheetState();
}

class _GiveAdvanceSheetState extends ConsumerState<_GiveAdvanceSheet> {
  final _amount = TextEditingController();
  final _perRun = TextEditingController();
  final _note = TextEditingController();
  String? _accountId;
  DateTime _on = DateTime.now();
  bool _busy = false;
  String? _error;
  bool _maySaved = false;

  /// Made once per sheet: a second slide after a lost reply hands back the
  /// advance already given instead of giving it again.
  final String _id = 'ADV-${const Uuid().v4()}';

  @override
  void dispose() {
    _amount.dispose();
    _perRun.dispose();
    _note.dispose();
    super.dispose();
  }

  double get _amt => double.tryParse(_amount.text.trim()) ?? 0;
  double get _per => double.tryParse(_perRun.text.trim()) ?? 0;

  Future<void> _give() async {
    if (_busy) return;
    if (isOffline(ref)) {
      setState(() => _error = offlineAdvanceText);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) {
        throw Exception('Could not tell which shop this is. Sign in again.');
      }
      final res = await giveAdvance(
        supabase,
        tenantId: ctx.tenantId,
        id: _id,
        employeeId: widget.employee.id,
        amount: _amt,
        accountId: _accountId!,
        givenOn: isoDay(_on),
        recoveryPerRun: _per,
        note: _note.text,
      );
      _done(res['replayed'] == true);
    } catch (e) {
      debugPrint('[advances] give failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _maySaved = !advanceWriteOutcome(e).refused;
        _error = advanceFailText(e, refusedLead: 'Nothing was given.');
      });
    }
  }

  void _done(bool replayed) {
    invalidateAdvances(ref, widget.employee.id);
    ref.invalidate(accountsProvider);
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          replayed
              ? 'That advance was already given. Nothing was given twice.'
              : 'Gave ${Money.inr(_amt)} to ${widget.employee.name ?? 'employee'}',
        ),
      ),
    );
  }

  /// After a lost reply: is the advance there?
  Future<void> _check() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) {
        throw Exception('Could not tell which shop this is. Sign in again.');
      }
      final now = await fetchEmployeeAdvances(
        supabase,
        ctx.tenantId,
        widget.employee.id,
      );
      if (now.byId(_id) != null) {
        _done(false);
        return;
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _maySaved = false;
        _error = 'Checked: this advance was not given. You can slide again.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Could not check. (${payrollError(e)})';
      });
    }
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _on,
      firstDate: DateTime(2020),
      lastDate: DateTime.now(),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
            primary: Bl.ink,
            onPrimary: Bl.white,
            onSurface: Bl.ink,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null && mounted) setState(() => _on = picked);
  }

  @override
  Widget build(BuildContext context) {
    final emp = widget.employee;
    final first = firstName(emp);
    final accounts = moneyAccounts(
      ref.watch(accountsProvider).valueOrNull ?? const [],
    );
    _accountId ??= accounts.isEmpty
        ? null
        : (accounts.firstWhere(
            (a) => a.isDefault && a.type == 'CASH',
            orElse: () => accounts.firstWhere(
              (a) => a.type == 'CASH',
              orElse: () => accounts.first,
            ),
          )).id;
    final bal = widget.current.balance;
    final line = ref.watch(monthPayRunProvider).valueOrNull?.lineFor(emp.id);
    final earned = line?.netPay;
    final offline =
        ref.watch(connectivityProvider).valueOrNull == ConnectivityResult.none;
    final runs = runsNeeded(_amt, _per);
    final ready = _amt > 0 && _accountId != null && !_busy && !offline;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BlSheetTitle('Give Advance'),
        if (bal != null && bal.owes) ...[
          const SizedBox(height: 6),
          Text(
            '$first already owes ${Money.inr(bal.outstanding)}'
            '${bal.oldestOpenOn != null ? ' from ${shortDay(bal.oldestOpenOn!)}' : ''}.',
            style: Bl.inter(13, c: Bl.body, h: 1.4),
          ),
        ],
        if (earned != null && _amt > earned) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: Bl.amberSoft,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              'This is more than $first is still owed for ${monthNames[DateTime.now().month - 1]} '
              '(${Money.inr(earned)}). You can still give it; it comes back from the next pay runs.',
              style: Bl.inter(
                12.5,
                w: FontWeight.w500,
                c: Bl.amberDeep,
                h: 1.4,
              ),
            ),
          ),
        ],
        const SizedBox(height: 14),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              '₹',
              style: Bl.tight(30, w: FontWeight.w700, c: Bl.mute),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                controller: _amount,
                autofocus: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onChanged: (_) => setState(() {}),
                style: Bl.tight(34, w: FontWeight.w700, ls: -0.03),
                decoration: const InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: '0',
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text('to $first', style: Bl.inter(13, c: _grey)),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          'Paid from',
          style: Bl.tight(13, w: FontWeight.w600, c: Bl.ink3),
        ),
        const SizedBox(height: 6),
        if (accounts.isEmpty)
          Text(
            'No cash, bank or UPI account found. Add one in Accounts first.',
            style: Bl.inter(12.5, c: Bl.amberDeep),
          )
        else
          AccountChoice(
            accounts: accounts,
            selected: _accountId,
            onChanged: (id) => setState(() => _accountId = id),
          ),
        BlField(label: 'Date', value: dayLabel(_on), onTap: _pickDate),
        BlField(
          label: 'Take back each pay run',
          prefix: '₹',
          hint: '0',
          controller: _perRun,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          onChanged: (_) => setState(() {}),
          helper: runs == null
              ? 'Nothing is taken from pay automatically. You can take it all in a run, or collect it.'
              : 'Cleared in at least $runs pay ${runs == 1 ? 'run' : 'runs'}',
        ),
        BlField(
          label: 'Note',
          hint: 'What it is for',
          controller: _note,
          capitalization: TextCapitalization.sentences,
        ),
        if (offline) ...[
          const SizedBox(height: 10),
          const PayError(offlineAdvanceText),
        ],
        if (_error != null) ...[
          const SizedBox(height: 10),
          PayError(_error!),
          if (_maySaved) ...[
            const SizedBox(height: 8),
            BlButton(
              'Check again',
              kind: BlButtonKind.soft,
              loading: _busy,
              onTap: _busy ? null : _check,
            ),
          ],
        ],
        const SizedBox(height: 14),
        BlSlide(
          offline
              ? 'Needs a connection'
              : _amt > 0
              ? 'Slide to give ${Money.inr(_amt)}'
              : 'Type an amount',
          enabled: ready,
          onConfirmed: _give,
        ),
      ],
    );
  }
}

/// A list of accounts to pick one from (cash, bank, UPI) with its balance.
class AccountChoice extends StatelessWidget {
  final List<AccountModel> accounts;
  final String? selected;
  final ValueChanged<String> onChanged;
  const AccountChoice({
    super.key,
    required this.accounts,
    required this.selected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: Bl.tile,
      borderRadius: BorderRadius.circular(16),
    ),
    child: Column(
      children: [
        for (var i = 0; i < accounts.length; i++)
          Semantics(
            button: true,
            selected: accounts[i].id == selected,
            label: accounts[i].name,
            excludeSemantics: true,
            child: BlTap(
              onTap: () => onChanged(accounts[i].id),
              child: Container(
                padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
                decoration: BoxDecoration(
                  border: i == accounts.length - 1
                      ? null
                      : const Border(bottom: BorderSide(color: Bl.sep)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            accounts[i].name,
                            style: Bl.tight(14, w: FontWeight.w600),
                          ),
                          Text(
                            '${accountTypeLabel(accounts[i].type)} · ${Money.inr(accounts[i].balance)}',
                            style: Bl.inter(12, c: _grey),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      width: 22,
                      height: 22,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: accounts[i].id == selected ? Bl.ink : Bl.white,
                        border: Border.all(
                          color: accounts[i].id == selected ? Bl.ink : Bl.faint,
                          width: 1.5,
                        ),
                      ),
                      child: accounts[i].id == selected
                          ? const BlIcon(
                              '<path d="M5 12l5 5 9-10"/>',
                              size: 13,
                              color: Bl.white,
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

// ── Advance detail ─────────────────────────────────────────────────────────

class AdvanceDetailScreen extends ConsumerStatefulWidget {
  final Employee employee;
  final String advanceId;
  const AdvanceDetailScreen({
    super.key,
    required this.employee,
    required this.advanceId,
  });

  @override
  ConsumerState<AdvanceDetailScreen> createState() =>
      _AdvanceDetailScreenState();
}

class _AdvanceDetailScreenState extends ConsumerState<AdvanceDetailScreen> {
  final _perRun = TextEditingController();
  final _note = TextEditingController();
  String? _loadedFor;
  // Edits to the locked-once-recovered fields, while still editable.
  double? _amount;
  String? _accountId;
  DateTime? _givenOn;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _perRun.dispose();
    _note.dispose();
    super.dispose();
  }

  void _fill(StaffAdvance a) {
    final key =
        '${a.id}|${a.recoveryPerRun}|${a.note}|${a.amount}|${a.accountId}|${a.givenOn}';
    if (_loadedFor == key) return;
    _loadedFor = key;
    _perRun.text = _digits(a.recoveryPerRun);
    _note.text = a.note ?? '';
    _amount = null;
    _accountId = null;
    _givenOn = null;
  }

  bool _changed(StaffAdvance a) =>
      (double.tryParse(_perRun.text.trim()) ?? 0) != a.recoveryPerRun ||
      _note.text.trim() != (a.note ?? '').trim() ||
      _amount != null ||
      _accountId != null ||
      _givenOn != null;

  void _step(int by) {
    final now = double.tryParse(_perRun.text.trim()) ?? 0;
    final next = now + by;
    setState(() => _perRun.text = _digits(next < 0 ? 0 : next));
  }

  Future<void> _save(StaffAdvance a) async {
    if (_busy) return;
    if (isOffline(ref)) {
      setState(() => _error = offlineAdvanceText);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) {
        throw Exception('Could not tell which shop this is. Sign in again.');
      }
      await updateAdvance(
        supabase,
        tenantId: ctx.tenantId,
        advance: a,
        recoveryPerRun: double.tryParse(_perRun.text.trim()) ?? 0,
        note: _note.text,
        amount: _amount,
        accountId: _accountId,
        givenOn: _givenOn == null ? null : isoDay(_givenOn!),
      );
      invalidateAdvances(ref, widget.employee.id);
      ref.invalidate(accountsProvider);
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('Advance saved'),
        ),
      );
    } catch (e) {
      debugPrint('[advances] update failed: $e');
      invalidateAdvances(ref, widget.employee.id);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = advanceFailText(e, refusedLead: 'Not changed.');
      });
    }
  }

  Future<void> _editAmount(StaffAdvance a) async {
    final ctrl = TextEditingController(text: _digits(_amount ?? a.amount));
    final v = await showBlCustomDialog<String>(
      context: context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Amount', style: Bl.tight(16, w: FontWeight.w700)),
          BlField(
            label: 'Advance',
            prefix: '₹',
            controller: ctrl,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          ),
          const SizedBox(height: 14),
          BlButton(
            'Use this amount',
            onTap: () => Navigator.pop(ctx, ctrl.text.trim()),
          ),
          const SizedBox(height: 6),
          BlButton(
            'Cancel',
            kind: BlButtonKind.soft,
            onTap: () => Navigator.pop(ctx),
          ),
        ],
      ),
    );
    final n = double.tryParse(v ?? '');
    if (n != null && n > 0 && mounted) {
      setState(() => _amount = n == a.amount ? null : n);
    }
  }

  Future<void> _editAccount(StaffAdvance a, List<AccountModel> accounts) async {
    final names = accounts.map((x) => x.name).toList();
    final pick = await showBlPicker(
      context,
      title: 'Paid from',
      options: names,
      selected: accountName(accounts, _accountId ?? a.accountId),
    );
    if (pick == null || !mounted) return;
    final id = accounts.firstWhere((x) => x.name == pick).id;
    setState(() => _accountId = id == a.accountId ? null : id);
  }

  Future<void> _editDate(StaffAdvance a) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _givenOn ?? DateTime.tryParse(a.givenOn) ?? DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime.now(),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(
            primary: Bl.ink,
            onPrimary: Bl.white,
            onSurface: Bl.ink,
          ),
        ),
        child: child!,
      ),
    );
    if (picked != null && mounted) {
      setState(() => _givenOn = isoDay(picked) == a.givenOn ? null : picked);
    }
  }

  Future<void> _cancel(StaffAdvance a, List<AccountModel> accounts) async {
    final yes = await showBlCustomDialog<bool>(
      context: context,
      builder: (ctx) => _CancelAdvance(
        employee: widget.employee,
        advance: a,
        accountName: accountName(accounts, a.accountId),
      ),
    );
    if (yes == true && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(employeeAdvancesProvider(widget.employee.id));
    final data = async.valueOrNull;
    final a = data?.byId(widget.advanceId);
    final all =
        ref.watch(accountsProvider).valueOrNull ?? const <AccountModel>[];
    final accounts = moneyAccounts(all);
    if (a != null) _fill(a);
    final events = a == null
        ? const <AdvanceEvent>[]
        : data!
              .eventsOf(a.id)
              .where(
                (e) => const [
                  'RECOVERY',
                  'COLLECTION',
                  'WRITE_OFF',
                ].contains(e.event),
              )
              .toList();

    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            BlBackHeader(
              title: 'Advance Detail',
              subtitle:
                  '${widget.employee.name ?? 'Employee'}${a == null ? '' : ' · ${a.title}'}',
            ),
            Expanded(
              child: a == null
                  ? Center(
                      child: async.isLoading
                          ? const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.4,
                                color: Bl.ink,
                              ),
                            )
                          : Padding(
                              padding: const EdgeInsets.all(16),
                              child: PayError(
                                async.hasError
                                    ? 'Could not load this advance. (${payrollError(async.error!)})'
                                    : 'This advance is no longer here. It may have been cancelled.',
                              ),
                            ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                      children: [
                        _StatusCard(advance: a),
                        const SizedBox(height: 8),
                        _editableFact(
                          'Amount',
                          Money.inr(_amount ?? a.amount),
                          a.editable,
                          () => _editAmount(a),
                        ),
                        _editableFact(
                          'Paid from',
                          accountName(all, _accountId ?? a.accountId),
                          a.editable,
                          () => _editAccount(a, accounts),
                        ),
                        _editableFact(
                          'Given',
                          _givenOn != null
                              ? dayLabel(_givenOn!)
                              : givenLabel(a),
                          a.editable,
                          () => _editDate(a),
                          last: true,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          a.editable
                              ? 'All of this can still be changed until the first pay run takes some back.'
                              : 'Amount, account and date are locked because ${Money.inr(a.takenBack)} has been taken back. It can no longer be cancelled.',
                          style: Bl.inter(12, c: _grey, h: 1.4),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: BlField(
                                label: 'Take back each pay run',
                                prefix: '₹',
                                controller: _perRun,
                                keyboardType: TextInputType.number,
                                inputFormatters: [
                                  FilteringTextInputFormatter.digitsOnly,
                                ],
                                onChanged: (_) => setState(() {}),
                              ),
                            ),
                            const SizedBox(width: 8),
                            _roundStep(
                              '−',
                              'Take back less',
                              () => _step(-100),
                            ),
                            const SizedBox(width: 6),
                            _roundStep('+', 'Take back more', () => _step(100)),
                          ],
                        ),
                        if (!a.editable)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              'Changes the next run onwards.',
                              style: Bl.inter(12, c: _grey),
                            ),
                          ),
                        BlField(
                          label: 'Note',
                          controller: _note,
                          capitalization: TextCapitalization.sentences,
                          onChanged: (_) => setState(() {}),
                        ),
                        if (events.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(
                            'Taken back',
                            style: Bl.tight(13, w: FontWeight.w600, c: Bl.ink3),
                          ),
                          for (final e in events)
                            PayFact(
                              '${switch (e.event) {
                                'RECOVERY' => _cap(runName(e)),
                                'COLLECTION' => 'Paid back',
                                _ => 'Written off',
                              }} · ${shortStamp(e.recordedAt)}',
                              '− ${Money.inr(e.amount)}',
                              valueColor: _greenDeep,
                              last: e == events.last,
                            ),
                        ],
                        if (_error != null) ...[
                          const SizedBox(height: 10),
                          PayError(_error!),
                        ],
                      ],
                    ),
            ),
            if (a != null)
              Container(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: Bl.sep)),
                ),
                child: Row(
                  children: [
                    if (a.cancellable) ...[
                      Expanded(
                        child: BlButton(
                          'Cancel advance',
                          kind: BlButtonKind.danger,
                          onTap: _busy ? null : () => _cancel(a, all),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: BlButton(
                        'Save changes',
                        loading: _busy,
                        onTap: _busy || !_changed(a) ? null : () => _save(a),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _editableFact(
    String label,
    String value,
    bool editable,
    VoidCallback onTap, {
    bool last = false,
  }) {
    final fact = PayFact(label, value, last: last);
    if (!editable) return fact;
    return Semantics(
      button: true,
      label: 'Change $label, $value',
      excludeSemantics: true,
      child: BlTap(
        onTap: onTap,
        child: Row(
          children: [
            Expanded(child: fact),
            const SizedBox(width: 4),
            const BlIcon(BlIcons.chevronRight, size: 14, color: Bl.faint),
          ],
        ),
      ),
    );
  }

  Widget _roundStep(String glyph, String label, VoidCallback onTap) =>
      Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: BlTap(
          onTap: onTap,
          child: Container(
            width: 44,
            height: 44,
            margin: const EdgeInsets.only(bottom: 3),
            alignment: Alignment.center,
            decoration: const BoxDecoration(
              color: Bl.well,
              shape: BoxShape.circle,
            ),
            child: Text(glyph, style: Bl.tight(20, w: FontWeight.w600)),
          ),
        ),
      );
}

class _StatusCard extends StatelessWidget {
  final StaffAdvance advance;
  const _StatusCard({required this.advance});

  @override
  Widget build(BuildContext context) {
    final a = advance;
    final (String word, Color fg, Color bg) = !a.isOpen
        ? (
            a.status == 'SETTLED' ? 'Settled' : 'Cleared',
            _greenDeep,
            const Color(0xFFE3F5EA),
          )
        : a.takenBack > 0
        ? ('Being taken back', const Color(0xFF1D4E9E), const Color(0xFFE4EEFF))
        : ('Pending', const Color(0xFF8A5A00), const Color(0xFFFFF1DC));
    final runs = a.runsToClear;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: Bl.tile,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Left to take back',
                  style: Bl.inter(12.5, w: FontWeight.w500, c: _grey),
                ),
              ),
              BlStatusPill(word, fg: fg, bg: bg),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            Money.inr(a.outstanding),
            style: Bl.tight(32, w: FontWeight.w700, ls: -0.03),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  a.takenBack > 0
                      ? '${Money.inr(a.takenBack)} of ${Money.inr(a.amount)} taken back'
                      : 'Nothing taken back yet',
                  style: Bl.inter(12.5, c: Bl.body),
                ),
              ),
              if (a.isOpen)
                Text(
                  runs == null
                      ? 'Not taken from pay'
                      : 'At least $runs ${runs == 1 ? 'run' : 'runs'}${a.takenBack > 0 ? ' left' : ''}',
                  style: Bl.inter(12.5, w: FontWeight.w500, c: Bl.ink3),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CancelAdvance extends ConsumerStatefulWidget {
  final Employee employee;
  final StaffAdvance advance;
  final String accountName;
  const _CancelAdvance({
    required this.employee,
    required this.advance,
    required this.accountName,
  });

  @override
  ConsumerState<_CancelAdvance> createState() => _CancelAdvanceState();
}

class _CancelAdvanceState extends ConsumerState<_CancelAdvance> {
  bool _busy = false;
  String? _error;

  Future<void> _go() async {
    if (_busy) return;
    if (isOffline(ref)) {
      setState(() => _error = offlineAdvanceText);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) {
        throw Exception('Could not tell which shop this is. Sign in again.');
      }
      await cancelAdvance(
        supabase,
        tenantId: ctx.tenantId,
        id: widget.advance.id,
      );
      invalidateAdvances(ref, widget.employee.id);
      ref.invalidate(accountsProvider);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context, true);
      messenger.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            'Advance cancelled. ${Money.inr(widget.advance.amount)} is back in ${widget.accountName}.',
          ),
        ),
      );
    } catch (e) {
      debugPrint('[advances] cancel failed: $e');
      invalidateAdvances(ref, widget.employee.id);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = advanceFailText(e, refusedLead: 'Not cancelled.');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.advance;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Cancel this advance?',
          style: Bl.tight(17, w: FontWeight.w700, ls: -0.02),
        ),
        const SizedBox(height: 6),
        Text(
          'The ${Money.inr(a.amount)} goes back into ${widget.accountName} and the advance is removed. '
          'Nothing has been taken back from ${firstName(widget.employee)} yet.',
          style: Bl.inter(13, c: const Color(0xFF55595F), h: 1.45),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: Bl.tile,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            children: [
              PayFact('Advance', Money.inr(a.amount)),
              PayFact('Back into', widget.accountName, last: true),
            ],
          ),
        ),
        if (_error != null) ...[const SizedBox(height: 10), PayError(_error!)],
        const SizedBox(height: 14),
        BlSlide('Slide to cancel advance', enabled: !_busy, onConfirmed: _go),
        const SizedBox(height: 6),
        BlButton(
          'Keep it',
          kind: BlButtonKind.soft,
          onTap: _busy ? null : () => Navigator.pop(context, false),
        ),
      ],
    );
  }
}

// ── Settle (someone who has left and still owes) ───────────────────────────

/// The "Settle Advance" part of an employee's sheet (hr-adv-16 … 18): what
/// was given and taken back, then collect the rest or write it off.
class SettleAdvanceBlock extends ConsumerStatefulWidget {
  final Employee employee;
  const SettleAdvanceBlock({super.key, required this.employee});

  @override
  ConsumerState<SettleAdvanceBlock> createState() => _SettleAdvanceBlockState();
}

class _SettleAdvanceBlockState extends ConsumerState<SettleAdvanceBlock> {
  int _mode = 0; // 0 collect · 1 write off
  final _amount = TextEditingController();
  String? _accountId;
  String? _filledFor;
  bool _busy = false;
  String? _error;
  bool _maySaved = false;

  /// One per amount on screen: a retry after a lost reply is the same
  /// settlement, never a second one.
  String _opId = const Uuid().v4();

  /// A different settlement on screen gets its own id -- except while a
  /// lost reply is unresolved: that one may have saved, and a retry must
  /// carry its id.
  void _newOp() {
    if (_maySaved) return;
    _error = null;
    _opId = const Uuid().v4();
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _settle(AdvanceBalance bal) async {
    if (_busy) return;
    if (isOffline(ref)) {
      setState(() => _error = offlineAdvanceText);
      return;
    }
    final collect = _mode == 0;
    final amount = collect
        ? (double.tryParse(_amount.text.trim()) ?? 0)
        : bal.outstanding;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ctx = await ref.read(tenantContextProvider.future);
      if (ctx == null) {
        throw Exception('Could not tell which shop this is. Sign in again.');
      }
      await settleAdvance(
        supabase,
        tenantId: ctx.tenantId,
        opId: _opId,
        employeeId: widget.employee.id,
        mode: collect ? 'COLLECT' : 'WRITE_OFF',
        amount: amount,
        accountId: _accountId,
        on: isoDay(DateTime.now()),
      );
      _opId = const Uuid().v4();
      invalidateAdvances(ref, widget.employee.id);
      ref.invalidate(accountsProvider);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _maySaved = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            collect
                ? 'Collected ${Money.inr(amount)}'
                : 'Wrote off ${Money.inr(amount)}',
          ),
        ),
      );
    } catch (e) {
      debugPrint('[advances] settle failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _maySaved = !advanceWriteOutcome(e).refused;
        _error = advanceFailText(e, refusedLead: 'Nothing was settled.');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(employeeAdvancesProvider(widget.employee.id));
    final data = async.valueOrNull;
    final bal = data?.balance;
    final all =
        ref.watch(accountsProvider).valueOrNull ?? const <AccountModel>[];
    final accounts = moneyAccounts(all);
    final offline =
        ref.watch(connectivityProvider).valueOrNull == ConnectivityResult.none;
    if (async.hasError && data == null) {
      return PayError(
        'Could not load the advance. (${payrollError(async.error!)})',
      );
    }
    if (data == null || bal == null) return const SizedBox.shrink();

    if (!bal.owes) {
      if (!bal.settled) return const SizedBox.shrink();
      AdvanceEvent? last;
      for (final e in data.history) {
        if (e.event == 'COLLECTION' || e.event == 'WRITE_OFF') {
          last = e;
          break;
        }
      }
      return Container(
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(
          color: const Color(0xFFE3F5EA),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Advance settled',
              style: Bl.tight(14.5, w: FontWeight.w600, c: _greenDeep),
            ),
            if (last != null) ...[
              const SizedBox(height: 2),
              Text(
                last.event == 'COLLECTION'
                    ? '${Money.inr(last.amount)} collected into ${accountName(all, last.accountId)} · ${shortStamp(last.recordedAt)}'
                    : '${Money.inr(last.amount)} written off · ${shortStamp(last.recordedAt)}',
                style: Bl.inter(12.5, c: _greenDeep),
              ),
            ],
          ],
        ),
      );
    }

    if (_filledFor != '${bal.outstanding}') {
      _filledFor = '${bal.outstanding}';
      _amount.text = _digits(bal.outstanding);
    }
    _accountId ??= accounts.isEmpty
        ? null
        : accounts
              .firstWhere((a) => a.type == 'CASH', orElse: () => accounts.first)
              .id;
    final typed = double.tryParse(_amount.text.trim()) ?? 0;
    final collect = _mode == 0;
    final givenEvents = data.history
        .where((e) => e.event == 'GIVEN' || e.event == 'RECOVERY')
        .toList()
        .reversed;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Text('Settle Advance', style: Bl.tight(15, w: FontWeight.w700)),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: Bl.tile,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            children: [
              for (final e in givenEvents)
                PayFact(
                  e.event == 'GIVEN'
                      ? 'Advance given ${shortDay(e.onDate)}'
                      : 'Taken back in ${runName(e)}, ${shortDay(e.onDate)}',
                  e.event == 'GIVEN'
                      ? Money.inr(e.amount)
                      : '− ${Money.inr(e.amount)}',
                  valueColor: e.event == 'GIVEN' ? null : _greenDeep,
                ),
              PayFact(
                'Still owed',
                Money.inr(bal.outstanding),
                strong: true,
                last: true,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        PayChoice(
          labels: const ['Collect', 'Write off'],
          index: _mode,
          onChanged: (i) => setState(() {
            _mode = i;
            _newOp();
          }),
        ),
        const SizedBox(height: 10),
        if (collect) ...[
          Text(
            'Into',
            style: Bl.tight(13, w: FontWeight.w600, c: Bl.ink3),
          ),
          const SizedBox(height: 6),
          if (accounts.isEmpty)
            Text(
              'No cash, bank or UPI account found.',
              style: Bl.inter(12.5, c: Bl.amberDeep),
            )
          else
            AccountChoice(
              accounts: accounts,
              selected: _accountId,
              onChanged: (id) => setState(() {
                _accountId = id;
                _newOp();
              }),
            ),
          BlField(
            label: 'Amount collected',
            prefix: '₹',
            controller: _amount,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onChanged: (_) => setState(_newOp),
            helper:
                'Less than ${Money.inr(bal.outstanding)} leaves the rest owing.',
          ),
        ] else
          Text(
            'This counts as an expense. ${Money.inr(bal.outstanding)} is added to Expenses as '
            '“Staff advance written off” and this month’s profit goes down by ${Money.inr(bal.outstanding)}. No money moves.',
            style: Bl.inter(12.5, c: Bl.body, h: 1.45),
          ),
        if (offline) ...[
          const SizedBox(height: 10),
          const PayError(offlineAdvanceText),
        ],
        if (_error != null) ...[
          const SizedBox(height: 10),
          PayError(_error!),
          if (_maySaved) ...[
            const SizedBox(height: 8),
            BlButton(
              'Check again',
              kind: BlButtonKind.soft,
              onTap: () {
                invalidateAdvances(ref, widget.employee.id);
                setState(() {
                  _error =
                      'Checked again: the figures above are what is saved now.';
                  _maySaved = false;
                });
              },
            ),
          ],
        ],
        const SizedBox(height: 12),
        BlSlide(
          offline
              ? 'Needs a connection'
              : collect
              ? 'Slide to collect ${Money.inr(typed)}'
              : 'Slide to write off ${Money.inr(bal.outstanding)}',
          enabled:
              !_busy &&
              !offline &&
              (collect ? typed > 0 && _accountId != null : true),
          onConfirmed: () => _settle(bal),
        ),
      ],
    );
  }
}

/// "Advance ₹5,000" beside a name; "Owes ₹1,200" for someone who has left.
class AdvancePill extends StatelessWidget {
  final Employee employee;
  final AdvanceBalance balance;
  const AdvancePill(this.employee, this.balance, {super.key});

  @override
  Widget build(BuildContext context) => employee.statusKey == 'INACTIVE'
      ? BlStatusPill(
          'Owes ${Money.inr(balance.outstanding)}',
          fg: const Color(0xFF8A5A00),
          bg: const Color(0xFFFFF1C9),
        )
      : BlStatusPill(
          'Advance ${Money.inr(balance.outstanding)}',
          fg: const Color(0xFF3C434B),
          bg: const Color(0xFFEEF0F2),
        );
}
