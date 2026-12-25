import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/sync_control.dart';

/// Gives a report the answer of one of its reads.
typedef ReportRead = AsyncValue<T> Function<T>(FutureProvider<T> read);

/// Keeps an open report current: its [reads] are asked again when the report is
/// opened (or a period is chosen that was read before), on a pull down, and once
/// after Sync now. A read that has never been asked, or is on its way, is not
/// asked twice.
///
/// The figures change together. Until every read is back the old ones stay, under
/// a line that says so, and when one fails they stay too, with a word that they
/// are from before and a Try again. Give it a key per shop and period: another period is another
/// report.
class ReportReads extends ConsumerStatefulWidget {
  final List<FutureProvider<Object?>> reads;
  final Widget Function(BuildContext context, ReportRead read) builder;
  const ReportReads({super.key, required this.reads, required this.builder});

  /// Asks the reads of the report around [context] again; null outside one.
  static VoidCallback? retryOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_Retry>()?.again;

  @override
  ConsumerState<ReportReads> createState() => _ReportReadsState();
}

class _ReportReadsState extends ConsumerState<ReportReads> {
  /// The last complete set of answers, in the order of [ReportReads.reads].
  List<Object?>? _shown;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    final reads = widget.reads;
    final before = [
      for (final p in reads)
        if (ref.exists(p) && !ref.read(p).isLoading) p
    ];
    if (before.isEmpty) return;
    if (before.length == reads.length) {
      final had = [for (final p in reads) ref.read(p)];
      // After a failed refresh one read can be newer than another: then the old
      // figures are not one set, and none are shown.
      if (had.every((v) => v.hasValue) &&
          (had.length == 1 || !had.any((v) => v.hasError))) {
        _shown = [for (final v in had) v.value];
      }
    }
    // Not while the page is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) before.forEach(ref.invalidate);
    });
  }

  Future<void> _again() async {
    widget.reads.forEach(ref.invalidate);
    for (final p in widget.reads) {
      try {
        await ref.read(p.future);
      } catch (_) {/* the page says it */}
      if (!mounted) return;
    }
  }

  AsyncValue<T> _read<T>(FutureProvider<T> p) {
    final shown = _shown;
    if (shown != null) {
      return AsyncData<T>(shown[widget.reads.indexOf(p)] as T);
    }
    final v = ref.watch(p);
    if (v.isLoading) return AsyncLoading<T>();
    if (v.hasError) return AsyncError<T>(v.error!, v.stackTrace!);
    return AsyncData<T>(v.value as T);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(syncNowDoneProvider, (_, _) => _again());
    final now = [for (final p in widget.reads) ref.watch(p)];
    final reading = now.any((v) => v.isLoading);
    if (!reading) {
      _failed = now.any((v) => v.hasError);
      if (!_failed) _shown = [for (final v in now) v.value];
    }
    return _Retry(
      again: _again,
      child: Column(
        children: [
          if (_failed && _shown != null)
            _FromBefore(reading: reading, onRetry: _again)
          else if (reading && _shown != null)
            const _Refreshing(),
          Expanded(
            child: RefreshIndicator(
              color: Bl.amber,
              onRefresh: _again,
              child: Builder(builder: (c) => widget.builder(c, _read)),
            ),
          ),
        ],
      ),
    );
  }
}

class _Retry extends InheritedWidget {
  final VoidCallback again;
  const _Retry({required this.again, required super.child});

  @override
  bool updateShouldNotify(_Retry old) => false;
}

/// The web's own words for it.
class _Refreshing extends StatelessWidget {
  const _Refreshing();

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('report-refreshing'),
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
        child: Text('Refreshing… the figures below are from before.',
            style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
      );
}

class _FromBefore extends StatelessWidget {
  final bool reading;
  final VoidCallback onRetry;
  const _FromBefore({required this.reading, required this.onRetry});

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('report-from-before'),
        margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
        decoration: BoxDecoration(
            color: Bl.tile, borderRadius: BorderRadius.circular(14)),
        child: Row(
          children: [
            Expanded(
              child: Text(
                  'The latest figures could not be read. These are from before.',
                  style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
            ),
            const SizedBox(width: 10),
            BlTap(
              key: const Key('report-read-again'),
              onTap: reading ? null : onRetry,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(reading ? 'Reading…' : 'Try again',
                    style: Bl.tight(13, w: FontWeight.w600)),
              ),
            ),
          ],
        ),
      );
}
