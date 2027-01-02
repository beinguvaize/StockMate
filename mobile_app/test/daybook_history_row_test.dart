// Day Book History: on a narrow phone and with large text the date and the
// money are never cut. The pill takes its own line first; the money goes below
// when it cannot stand beside the date.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_history_screen.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart' show dayBookDateLabel;
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';

DayBookRecord day(String date, double closing, double? variance, {bool closed = true}) => DayBookRecord(
      id: date, tenantId: 'T1', date: date, openingBalance: closing, closingBalance: closing,
      totalSales: 1234567, totalExpenses: 234567, variance: variance, isClosed: closed);

void main() {
  final year = DateTime.now().year;
  final days = [
    day('$year-01-03', 52340.25, -1240.75),
    day('$year-01-02', 5234567.25, -123456.75),
    // Carries its year.
    day('2025-12-31', 5234567.25, 1240.75),
    day('2025-12-30', 52340.25, 0),
    day('2025-12-29', 5234567.25, null, closed: false),
  ];

  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  Future<void> open(WidgetTester t, double width, double scale) async {
    // Real letter shapes: the test ones are as wide as they are high.
    await t.runAsync(() async {
      for (final (family, file) in [
        ('Inter_regular', 'Inter-Regular'), ('Inter_500', 'Inter-Medium'), ('Inter_600', 'Inter-SemiBold'), ('Inter_700', 'Inter-Bold'),
        ('InterTight_500', 'InterTight-Medium'), ('InterTight_600', 'InterTight-SemiBold'), ('InterTight_700', 'InterTight-Bold'),
      ]) {
        final bytes = File('../desktop-rs/print/fonts/$file.ttf').readAsBytesSync();
        await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      }
    });
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = Size(width, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        dayBookListProvider.overrideWith((ref) async => days),
        dayLedgerProvider.overrideWith((ref, date) => throw StateError('not read here')),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: MediaQuery(
          data: MediaQueryData(size: Size(width, 2600), textScaler: TextScaler.linear(scale)),
          child: const RepaintBoundary(key: Key('page'), child: DayBookHistoryScreen()),
        ),
      ),
    ));
    await t.pump();
    await t.pump();
  }

  for (final width in [320.0, 360.0, 411.0]) {
    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets('${width.toInt()} wide, text at ${(scale * 100).toInt()}%: nothing is cut', (t) async {
        await open(t, width, scale); // an overflow fails the test by itself

        final rows = find.ancestor(of: find.byType(BlStatusPill), matching: find.byType(BlTap));
        expect(rows, findsNWidgets(days.length));
        for (var i = 0; i < days.length; i++) {
          final row = rows.at(i);
          final date = find.descendant(of: row, matching: find.text(
              dayBookDateLabel(days[i].date, year: !days[i].date.startsWith('$year'))));
          final money = find.descendant(of: row,
              matching: find.text(days[i].closingBalance == 52340.25 ? '₹52,340.25' : '₹52,34,567.25'));
          final pill = find.descendant(of: row, matching: find.byType(BlStatusPill));
          final texts = find.descendant(of: row, matching: find.byType(RichText));
          for (final e in texts.evaluate()) {
            final p = e.renderObject! as RenderParagraph;
            expect(p.didExceedMaxLines, isFalse, reason: p.text.toPlainText());
          }
          for (final one in [date, money]) {
            final p = t.renderObject<RenderParagraph>(find.descendant(of: one, matching: find.byType(RichText)));
            expect(p.size.width, greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity) - 0.01),
                reason: '${p.text.toPlainText()} is whole and on one line');
          }
          final boxes = [for (final f in [date, money, pill]) t.getRect(f)];
          for (final b in boxes) {
            expect(b.left >= 0 && b.right <= width, isTrue);
          }
          expect(boxes[0].overlaps(boxes[1]) || boxes[0].overlaps(boxes[2]) || boxes[1].overlaps(boxes[2]), isFalse);
        }
        // The totals above the list, each whole and on one line.
        for (final s in ['₹50,00,000', '₹61.7L', '₹11.7L']) {
          expect(t.renderObject<RenderParagraph>(find.descendant(of: find.text(s), matching: find.byType(RichText)))
              .didExceedMaxLines, isFalse);
          expect(t.getRect(find.text(s)).right, lessThanOrEqualTo(width));
        }
      });
    }
  }

  testWidgets('with room, the day reads as before: date, pill and money on one line', (t) async {
    await open(t, 411, 1);
    final date = t.getRect(find.text(dayBookDateLabel('$year-01-03', year: false)));
    expect(t.getRect(find.text('Short ₹1,240.75')).center.dy, closeTo(date.center.dy, 2));
    expect(t.getRect(find.text('₹52,340.25').first).left, greaterThan(date.right));
  });
}
