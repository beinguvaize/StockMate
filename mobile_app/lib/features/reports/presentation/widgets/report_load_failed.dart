// A report that could not be read (phone GST net drawing, board D): the app's
// error card over the whole screen. Support code, one plain sentence, Try
// again, reference in Details. No figures, never the raw error. The real
// error is logged (captureError prints it and queues it for support).

import 'package:flutter/material.dart';

import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/errors/bl_error_card.dart';
import 'package:mobile_app/core/errors/error_capture.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/errors/error_report.dart';

/// The read's own result: the code the error maps to, with the outcome
/// "No change to the books" (a read never changes anything).
ErrorResult readFailure(Object error) {
  final base = classifyError(error, sent: true);
  return ErrorResult(base.info,
      outcome: ErrorOutcome.noChange, serverReason: base.serverReason);
}

/// "Could not load GSTR-3B: server busy. Nothing was changed. Wait a minute
/// and tap Try again." Codes whose advice is about a write that may have
/// saved get plain read advice instead.
String readFailedMessage(ErrorResult r, String what) {
  final info = r.info;
  final title = info.title.isEmpty
      ? ''
      : '${info.title[0].toLowerCase()}${info.title.substring(1)}';
  final advice = info.outcome == ErrorOutcome.mayHaveSaved
      ? 'Tap Try again.'
      : info.code == 'NET-01'
          ? 'Connect to the internet and tap Try again.'
          : info.advice;
  return 'Could not load $what: $title. Nothing was changed. $advice';
}

class ReportLoadFailed extends StatefulWidget {
  final Object error;
  final StackTrace? stack;

  /// "GSTR-3B": used in the sentence and as the logged screen name.
  final String what;
  final String? tenantId;
  final VoidCallback onRetry;

  const ReportLoadFailed({
    super.key,
    required this.error,
    this.stack,
    required this.what,
    required this.tenantId,
    required this.onRetry,
  });

  @override
  State<ReportLoadFailed> createState() => _ReportLoadFailedState();
}

class _ReportLoadFailedState extends State<ReportLoadFailed> {
  ErrorReport? _report;

  @override
  void initState() {
    super.initState();
    _capture();
  }

  @override
  void didUpdateWidget(ReportLoadFailed old) {
    super.didUpdateWidget(old);
    if (!identical(old.error, widget.error)) _capture();
  }

  Future<void> _capture() async {
    final error = widget.error;
    final report = await captureError(error, widget.stack,
        screen: widget.what,
        action: 'Load ${widget.what}',
        tenantId: widget.tenantId,
        result: readFailure(error));
    if (mounted && identical(error, widget.error)) {
      setState(() => _report = report);
    }
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
      children: [
        if (report == null)
          const SizedBox(height: 120)
        else
          BlErrorCard(
            report: report,
            message: readFailedMessage(report.result, widget.what),
            actions: [
              BlErrorAction('Try again',
                  key: const Key('report-try-again'),
                  primary: true,
                  onTap: widget.onRetry),
            ],
          ),
        const SizedBox(height: 14),
        Text('No figures are shown until all of ${widget.what} loads.',
            textAlign: TextAlign.center,
            style: Bl.inter(12.5, c: Bl.body, h: 1.4)),
      ],
    );
  }
}
