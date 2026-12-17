// Till bills: the reads and the one write behind the Till bills screen, the
// drawer count and the Sales card. Server: till_exceptions_list (STABLE) and
// till_exception_resolve (20270184_till_sales.sql). Nothing here writes money
// or stock; the only write is marking a row dealt with, and it is sent
// straight to the server, online only, never through the offline send queue.
//
// ── Does this shop have a till? ────────────────────────────────────────────
// The same rule as the web (src/hooks/useTillBills.js): the server keeps
// registered tills where no app login may read them, so a shop "has a till"
// when the server holds anything from one: a till exception of any status
// (till_exceptions_list ALL, limit 1), or else a booked till bill
// (till_sales, limit 1). Asked only for a login allowed to review, once per
// shop per session, [kTillCheckDelay] after something first shows the
// count, so it never runs during app start or beside the sync probe. A shop
// with no till costs two tiny reads per session and shows nothing.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/sales/data/till_bills.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// How long after the first look the "has a till?" check waits.
const kTillCheckDelay = Duration(seconds: 8);

/// The server calls. Tests hand in a fake.
abstract class TillBillsApi {
  Future<bool> isOnline();

  /// till_exceptions_list: {open_count, refused_open, items}.
  Future<Map<String, dynamic>> list(String status, int limit);

  /// True when the shop has at least one booked till bill.
  Future<bool> anyTillSale(String tenantId);

  /// Names and figures the rows do not carry. A failed part leaves its map
  /// empty; it never fails the list.
  Future<TillLookups> lookups(String tenantId, List<TillItem> items);

  /// till_exception_resolve: {ok, duplicate, id, resolved_at}.
  Future<Map<String, dynamic>> resolve(String id, String? note);

  /// The bill as the server has it now, for "Open bill"; null when gone.
  Future<Map<String, dynamic>?> saleRow(String tenantId, String saleId);
}

class SupabaseTillBillsApi implements TillBillsApi {
  static const _t = Duration(seconds: 15);

  @override
  Future<bool> isOnline() async =>
      (await Connectivity().checkConnectivity()) != ConnectivityResult.none;

  @override
  Future<Map<String, dynamic>> list(String status, int limit) async {
    // GET: the function is STABLE, and a read should look like one.
    final r = await supabase
        .rpc('till_exceptions_list',
            params: {'p_status': status, 'p_limit': limit}, get: true)
        .timeout(_t);
    return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
  }

  @override
  Future<bool> anyTillSale(String tenantId) async {
    final rows = await supabase
        .from('till_sales')
        .select('sale_id')
        .eq('tenant_id', tenantId)
        .limit(1)
        .timeout(_t);
    return (rows as List).isNotEmpty;
  }

  Future<List<Map<String, dynamic>>> _read(
      bool ask, Future<dynamic> Function() q, String what) async {
    if (!ask) return const [];
    try {
      final rows = await q().timeout(_t);
      return (rows as List).cast<Map<String, dynamic>>();
    } catch (e) {
      debugPrint('[till] lookup $what failed: $e');
      return const [];
    }
  }

  @override
  Future<TillLookups> lookups(String tenantId, List<TillItem> items) async {
    final ids = lookupIds(items);
    final res = await Future.wait([
      _read(ids.products.isNotEmpty,
          () => supabase.from('products').select('id,name').eq('tenant_id', tenantId).inFilter('id', ids.products),
          'products'),
      _read(ids.clients.isNotEmpty,
          () => supabase.from('clients').select('id,name').eq('tenant_id', tenantId).inFilter('id', ids.clients),
          'clients'),
      _read(
          ids.sales.isNotEmpty,
          () => supabase
              .from('till_sales')
              .select('sale_id,cashier_id,server_total,client_total,offline,billed_at')
              .eq('tenant_id', tenantId)
              .inFilter('sale_id', ids.sales),
          'till_sales'),
      _read(
          ids.shifts.isNotEmpty,
          () => supabase
              .from('till_shift_sessions')
              .select('id,cashier_id,opened_at,closed_at,opening_cash,bills_on_till,bills_on_server,provisional')
              .eq('tenant_id', tenantId)
              .inFilter('id', ids.shifts),
          'shifts'),
    ]);
    final userIds = {...ids.users};
    for (final r in [...res[2], ...res[3]]) {
      if (r['cashier_id'] != null) userIds.add('${r['cashier_id']}');
    }
    final users = await _read(
        userIds.isNotEmpty,
        () => supabase.from('users').select('id,name').eq('tenant_id', tenantId).inFilter('id', userIds.toList()),
        'users');
    Map<String, String> names(List<Map<String, dynamic>> rows) =>
        {for (final r in rows) '${r['id']}': '${r['name'] ?? ''}'};
    return TillLookups(
      products: names(res[0]),
      clients: names(res[1]),
      users: names(users),
      tillSales: {for (final r in res[2]) '${r['sale_id']}': r},
      shifts: {for (final r in res[3]) '${r['id']}': r},
    );
  }

  @override
  Future<Map<String, dynamic>> resolve(String id, String? note) async {
    final r = await supabase.rpc('till_exception_resolve',
        params: {'p_id': id, 'p_note': note}).timeout(_t);
    return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
  }

  @override
  Future<Map<String, dynamic>?> saleRow(String tenantId, String saleId) async =>
      await supabase
          .from('sales')
          .select()
          .eq('tenant_id', tenantId)
          .eq('id', saleId)
          .isFilter('deleted_at', null)
          .maybeSingle()
          .timeout(_t);
}

final tillBillsApiProvider = Provider<TillBillsApi>((ref) => SupabaseTillBillsApi());

/// Overridden in tests (zero).
final tillCheckDelayProvider = Provider<Duration>((ref) => kTillCheckDelay);

bool _denied(Object e) =>
    e is PostgrestException &&
    (e.code == '42501' || e.message.toLowerCase().contains('access denied'));

// ── the summary ────────────────────────────────────────────────────────────
class TillSummaryState {
  final TillSummary? data;
  final Object? error;
  final bool loading;
  const TillSummaryState({this.data, this.error, this.loading = false});
}

/// Who is asking: the open shop and whether its login may review.
typedef TillReviewer = ({String? tenantId, bool allowed});

final tillReviewerProvider = Provider<TillReviewer>((ref) => ref.watch(
    tenantContextProvider.select((v) {
      final c = v.valueOrNull;
      return (
        tenantId: c?.tenantId,
        allowed: c != null && canReviewTillBills(c.roles, c.permissions),
      );
    })));

class TillSummaryNotifier extends StateNotifier<TillSummaryState> {
  TillSummaryNotifier(this.api, this.who, this.delay) : super(const TillSummaryState());
  final TillBillsApi api;
  final TillReviewer who;
  final Duration delay;
  Timer? _timer;
  bool _asked = false;

  bool get _on => who.allowed && who.tenantId != null;

  /// The one check per session, [delay] from now. A login that may not
  /// review never asks.
  void start() {
    if (!_on || _asked || _timer != null) return;
    _timer = Timer(delay, () {
      _timer = null;
      load();
    });
  }

  /// Asks now (the once-per-session check, or a retry after it failed).
  Future<void> load() async {
    if (!_on || state.loading) return;
    final online = await _online();
    if (!mounted) return;
    if (!online) return; // retried when the internet is back
    _asked = true;
    state = TillSummaryState(data: state.data, loading: true);
    try {
      final r = await api.list('ALL', 1);
      final open = (r['open_count'] as num?)?.toInt() ?? 0;
      final refused = (r['refused_open'] as num?)?.toInt() ?? 0;
      var hasTill = r['items'] is List && (r['items'] as List).isNotEmpty;
      if (!hasTill) hasTill = await api.anyTillSale(who.tenantId!);
      if (!mounted) return;
      state = TillSummaryState(
          data: TillSummary(hasTill: hasTill, openCount: open, refusedOpen: refused));
    } catch (e) {
      if (!mounted) return;
      if (_denied(e)) {
        state = const TillSummaryState(
            data: TillSummary(hasTill: false, openCount: 0, refusedOpen: 0));
        return;
      }
      debugPrint('[till] summary read failed: $e');
      _asked = false; // a later online moment may ask again
      state = TillSummaryState(data: state.data, error: e);
    }
  }

  /// The internet came back: ask if the check has not answered yet.
  void onOnline() {
    if (_on && state.data == null && !state.loading && _timer == null) load();
  }

  /// The screen's own list read carries the same counts: keep the drawer and
  /// the Sales card in step without another request.
  void setCounts(int open, int refused) {
    if (open > 0) {
      // A count means a till: the check has its answer.
      _asked = true;
      _timer?.cancel();
      _timer = null;
    }
    final prev = state.data ?? const TillSummary(hasTill: false, openCount: 0, refusedOpen: 0);
    state = TillSummaryState(data: prev.withCounts(open, refused));
  }

  Future<bool> _online() async {
    try {
      return await api.isOnline();
    } catch (e) {
      debugPrint('[till] connectivity check failed: $e');
      return true; // let the call itself say
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

final tillSummaryProvider =
    StateNotifierProvider<TillSummaryNotifier, TillSummaryState>((ref) {
  final who = ref.watch(tillReviewerProvider);
  final n = TillSummaryNotifier(
      ref.read(tillBillsApiProvider), who, ref.read(tillCheckDelayProvider));
  // A login that may not review asks nothing and watches nothing.
  if (!who.allowed || who.tenantId == null) return n;
  ref.listen<AsyncValue<ConnectivityResult>>(connectivityProvider, (prev, next) {
    final was = prev?.valueOrNull, now = next.valueOrNull;
    if (now != null && now != ConnectivityResult.none && was == ConnectivityResult.none) {
      n.onOnline();
    }
  });
  n.start();
  return n;
});

// ── the list ───────────────────────────────────────────────────────────────
class TillListState {
  final List<TillItem> items;
  final TillLookups lookups;
  final int? openCount;
  final int? refusedOpen;
  final bool loading;

  /// The last read's failure; the rows above it are the last loaded list.
  final Object? error;

  /// The phone had no internet when it tried; nothing was asked.
  final bool offline;

  /// When [items] were read from the server; null = never this session.
  final DateTime? loadedAt;

  const TillListState({
    this.items = const [],
    this.lookups = TillLookups.empty,
    this.openCount,
    this.refusedOpen,
    this.loading = false,
    this.error,
    this.offline = false,
    this.loadedAt,
  });

  bool get everLoaded => loadedAt != null;

  /// Actions are off: what is shown is not known to be current.
  bool get readOnly => offline || error != null;

  TillListState copyWith({
    bool? loading,
    Object? error,
    bool clearError = false,
    bool? offline,
  }) =>
      TillListState(
        items: items,
        lookups: lookups,
        openCount: openCount,
        refusedOpen: refusedOpen,
        loading: loading ?? this.loading,
        error: clearError ? null : (error ?? this.error),
        offline: offline ?? this.offline,
        loadedAt: loadedAt,
      );
}

class TillListNotifier extends StateNotifier<TillListState> {
  TillListNotifier(this.api, this.who, this.done, this.onCounts)
      : super(const TillListState());
  final TillBillsApi api;
  final TillReviewer who;

  /// The "Dealt with" list (RESOLVED) instead of the open one.
  final bool done;
  final void Function(int open, int refused) onCounts;

  Future<void>? _inflight;

  /// One read at a time: a second call joins the one under way.
  Future<void> load() => _inflight ??= _load().whenComplete(() => _inflight = null);

  Future<void> _load() async {
    if (!who.allowed || who.tenantId == null) return;
    bool online;
    try {
      online = await api.isOnline();
    } catch (e) {
      debugPrint('[till] connectivity check failed: $e');
      online = true;
    }
    if (!mounted) return;
    if (!online) {
      state = state.copyWith(offline: true, loading: false);
      return;
    }
    state = state.copyWith(loading: true, offline: false);
    try {
      final r = await api.list(done ? 'RESOLVED' : 'OPEN', 500);
      final items = r['items'] is List
          ? (r['items'] as List)
              .whereType<Map>()
              .map((m) => Map<String, dynamic>.from(m))
              .toList()
          : <TillItem>[];
      final open = (r['open_count'] as num?)?.toInt() ?? 0;
      final refused = (r['refused_open'] as num?)?.toInt() ?? 0;
      final lk = await api.lookups(who.tenantId!, items);
      if (!mounted) return;
      state = TillListState(
        items: items,
        lookups: lk,
        openCount: open,
        refusedOpen: refused,
        loadedAt: DateTime.now(),
      );
      onCounts(open, refused);
    } catch (e) {
      debugPrint('[till] list read failed: $e');
      if (!mounted) return;
      state = state.copyWith(loading: false, error: e);
    }
  }
}

/// Kept for the session: offline, the last loaded list stays on screen.
final tillListProvider =
    StateNotifierProvider.family<TillListNotifier, TillListState, bool>((ref, done) {
  final n = TillListNotifier(ref.read(tillBillsApiProvider), ref.watch(tillReviewerProvider),
      done, (open, refused) => ref.read(tillSummaryProvider.notifier).setCounts(open, refused));
  // Read as soon as something shows it (and again when the shop or the
  // login changes, which makes a new one).
  Future.microtask(n.load);
  return n;
});

// ── the write ──────────────────────────────────────────────────────────────
enum TillWriteOutcome { done, offline, refused, unconfirmed }

class TillWriteResult {
  final TillWriteOutcome outcome;

  /// What to show: null when it went through.
  final String? text;
  const TillWriteResult(this.outcome, [this.text]);
  bool get ok => outcome == TillWriteOutcome.done;
}

/// Set aside (a refusal, [note] optional) or mark as seen (a flag). Online
/// only, straight to the server; never queued. Never throws, never hides the
/// server's reason, never says "not saved" when no answer came.
Future<TillWriteResult> resolveTillBill(TillBillsApi api, String id,
    {String? note, required String needsInternet}) async {
  try {
    if (!await api.isOnline()) {
      return TillWriteResult(TillWriteOutcome.offline, needsInternet);
    }
  } catch (e) {
    debugPrint('[till] connectivity check failed: $e');
  }
  final clean = (note ?? '').trim();
  try {
    final r = await api.resolve(id, clean.isEmpty ? null : (clean.length > 500 ? clean.substring(0, 500) : clean));
    if (r['ok'] != true) {
      return const TillWriteResult(
          TillWriteOutcome.refused, 'The server said: The server did not confirm it');
    }
    return const TillWriteResult(TillWriteOutcome.done);
  } catch (e) {
    debugPrint('[till] resolve failed: $e');
    final transport = classifyFailure(e) == FailureKind.transport;
    final msg = e is PostgrestException ? e.message : '$e';
    return TillWriteResult(
        transport ? TillWriteOutcome.unconfirmed : TillWriteOutcome.refused,
        writeErrorText(msg, transport: transport));
  }
}
