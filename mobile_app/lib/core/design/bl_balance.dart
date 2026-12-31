import 'package:flutter/material.dart';
import 'package:mobile_app/core/utils/money.dart';

import 'bl_tokens.dart';

/// A client's balance, one way everywhere (approved mockups client-balance
/// 1-5, the same rule as the web's lib/balanceState): one figure, never
/// negative, with one of three words. `amount` is the books' signed balance
/// (positive = the client owes the shop, negative = an advance). Display
/// only: the number itself is never changed here. Within half a rupee counts
/// as settled, the threshold the clients list already uses.
enum BlBalanceState { owes, advance, settled }

const double blSettledWithin = 0.5;

BlBalanceState blBalanceState(double amount) => amount.abs() <= blSettledWithin
    ? BlBalanceState.settled
    : amount > 0
        ? BlBalanceState.owes
        : BlBalanceState.advance;

/// The figure shown: the size of the balance, 0 when settled.
double blBalanceAbs(double amount) =>
    blBalanceState(amount) == BlBalanceState.settled ? 0 : amount.abs();

String blBalanceWord(BlBalanceState s) => switch (s) {
      BlBalanceState.owes => 'Owes you',
      BlBalanceState.advance => 'Advance',
      BlBalanceState.settled => 'Settled',
    };

/// The colours the clients list already used: red-deep owes, deep green advance.
const blAdvanceGreen = Color(0xFF17663A);
const blSettledGrey = Color(0xFF7A8088);

Color blBalanceColor(BlBalanceState s) => switch (s) {
      BlBalanceState.owes => Bl.redDeep,
      BlBalanceState.advance => blAdvanceGreen,
      BlBalanceState.settled => blSettledGrey,
    };

Color blBalanceSoft(BlBalanceState s) => switch (s) {
      BlBalanceState.owes => Bl.redSoft,
      BlBalanceState.advance => Bl.greenSoft,
      BlBalanceState.settled => Bl.tile,
    };

/// Read aloud: "Owes you 18,450 rupees" / "Advance 2,000 rupees" / "Settled".
String blBalanceLabel(double amount) {
  final s = blBalanceState(amount);
  if (s == BlBalanceState.settled) return 'Settled';
  return '${blBalanceWord(s)} ${Money.plain(blBalanceAbs(amount))} rupees';
}

/// Figure with its word under it, red / green / grey. [figure] is the figure's
/// size (list row 15, strip 19). A settled balance shows only the word.
class BlBalance extends StatelessWidget {
  final double amount;
  final double figure;
  final CrossAxisAlignment align;
  const BlBalance(this.amount,
      {super.key, this.figure = 15, this.align = CrossAxisAlignment.end});

  @override
  Widget build(BuildContext context) {
    final s = blBalanceState(amount);
    final c = blBalanceColor(s);
    return Semantics(
      label: blBalanceLabel(amount),
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: align,
        children: [
          if (s != BlBalanceState.settled)
            Text(Money.inr(blBalanceAbs(amount)),
                key: const Key('bl-balance-figure'),
                style: Bl.tight(figure, w: FontWeight.w700, c: c, h: 1.1)),
          Text(blBalanceWord(s),
              key: const Key('bl-balance-word'),
              style: Bl.inter(11.5, w: FontWeight.w500, c: c, h: 1.3)),
        ],
      ),
    );
  }
}

/// The big balance card: a soft tile in the state's colour, the word as an
/// uppercase label, the figure large, an optional caption and an optional
/// widget on the right (Statement). Client detail and Collect.
class BlBalanceCard extends StatelessWidget {
  final double amount;
  final String? caption;
  final Widget? trailing;
  const BlBalanceCard(this.amount, {super.key, this.caption, this.trailing});

  @override
  Widget build(BuildContext context) {
    final s = blBalanceState(amount);
    final c = blBalanceColor(s);
    return Semantics(
      label: blBalanceLabel(amount),
      container: true,
      child: Container(
        key: const Key('bl-balance-card'),
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        decoration: BoxDecoration(
            color: blBalanceSoft(s), borderRadius: BorderRadius.circular(16)),
        child: Row(
          children: [
            Expanded(
              child: ExcludeSemantics(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(blBalanceWord(s).toUpperCase(),
                        style: Bl.tight(11, w: FontWeight.w700, c: c, ls: 0.07)),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                          s == BlBalanceState.settled
                              ? Money.inr(0)
                              : Money.inr(blBalanceAbs(amount)),
                          maxLines: 1,
                          style: Bl.tight(30, w: FontWeight.w700, c: c, ls: -0.03, h: 1.1)),
                    ),
                    if (caption != null && caption!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(caption!,
                          style: Bl.inter(12.5, c: c.withValues(alpha: 0.85))),
                    ],
                  ],
                ),
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// New sale: what they owe now, and what it becomes with this bill
/// (balance + bill total, nothing paid: the worst case). Needs a client.
class BlBalanceStrip extends StatelessWidget {
  final double balance;
  final double billTotal;
  const BlBalanceStrip(
      {super.key, required this.balance, required this.billTotal});

  @override
  Widget build(BuildContext context) {
    final now = blBalanceState(balance);
    final afterAmt = balance + billTotal;
    final after = blBalanceState(afterAmt);
    Widget cell(String label, double amount, BlBalanceState s, Color bg) =>
        Expanded(
          child: Container(
            color: bg,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label.toUpperCase(),
                    style: Bl.tight(10.5,
                        w: FontWeight.w700, c: blBalanceColor(s), ls: 0.07)),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                      s == BlBalanceState.settled
                          ? 'Settled'
                          : Money.inr(blBalanceAbs(amount)),
                      maxLines: 1,
                      style: Bl.tight(19,
                          w: FontWeight.w700, c: blBalanceColor(s), h: 1.1)),
                ),
              ],
            ),
          ),
        );
    final afterLabel = switch (after) {
      BlBalanceState.owes => 'After this bill',
      BlBalanceState.advance => 'Advance after',
      BlBalanceState.settled => 'After this bill',
    };
    return Semantics(
      key: const Key('bl-balance-strip'),
      label: '${blBalanceLabel(balance)}. After this bill ${blBalanceLabel(afterAmt)}',
      excludeSemantics: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              cell(blBalanceWord(now), balance, now, blBalanceSoft(now)),
              Container(width: 1, color: Bl.white),
              cell(afterLabel, afterAmt, after, blBalanceSoft(after)),
            ],
          ),
        ),
      ),
    );
  }
}

/// The note under "after" in the checkout block.
String blAccountNote(double owes, double after) {
  final now = blBalanceState(owes);
  final aft = blBalanceState(after);
  final delta = ((after - owes) * 100).round() / 100;
  final same = delta.abs() <= blSettledWithin;
  if (now == BlBalanceState.advance && aft != BlBalanceState.advance) {
    return 'Advance used up';
  }
  if (now == BlBalanceState.advance) {
    return same
        ? 'No change'
        : '${Money.inr(blBalanceAbs(owes) - blBalanceAbs(after))} used';
  }
  if (same) return 'No change';
  return delta > 0
      ? '${Money.inr(delta)} more than now'
      : '${Money.inr(-delta)} less than now';
}

/// Checkout: owes now, + this bill, - paying now, = after (approved mockup
/// client-balance 5). Every figure comes in already worked out by the
/// screen: [after] is its own owedWithThisBill, never worked out here.
class BlClientAccount extends StatelessWidget {
  final double owes;
  final double bill;
  final double paying;
  final double after;
  const BlClientAccount({
    super.key,
    required this.owes,
    required this.bill,
    required this.paying,
    required this.after,
  });

  @override
  Widget build(BuildContext context) {
    final now = blBalanceState(owes);
    final aft = blBalanceState(after);
    final same = (after - owes).abs() <= blSettledWithin;
    // An advance this bill does not touch stays grey: nothing changes.
    final tone =
        aft == BlBalanceState.advance && same ? BlBalanceState.settled : aft;
    final nowLabel = switch (now) {
      BlBalanceState.owes => 'Owes you now',
      BlBalanceState.advance => 'Advance now',
      BlBalanceState.settled => 'Settled now',
    };
    final afterLabel = switch (aft) {
      BlBalanceState.owes => 'Will owe you after',
      BlBalanceState.advance => 'Advance left after',
      BlBalanceState.settled => 'Settled after',
    };
    Widget line(String l, String v, Color c, {Key? key}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            children: [
              Expanded(child: Text(l, style: Bl.inter(13, c: c))),
              const SizedBox(width: 8),
              // Big amounts at large text sizes shrink instead of overflowing.
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(v,
                      key: key,
                      maxLines: 1,
                      style: Bl.tight(13.5, w: FontWeight.w600, c: c == Bl.body ? Bl.ink : c)),
                ),
              ),
            ],
          ),
        );
    final tc = blBalanceColor(tone);
    return Container(
      key: const Key('bl-client-account'),
      decoration: BoxDecoration(
          color: Bl.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Bl.sep)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            child: Column(
              children: [
                line(nowLabel, Money.inr(blBalanceAbs(owes)), blBalanceColor(now),
                    key: const Key('ca-now')),
                line('This bill', '+ ${Money.inr(bill)}', Bl.body,
                    key: const Key('ca-bill')),
                line('Paying now', '− ${Money.inr(paying)}', Bl.body,
                    key: const Key('ca-paying')),
              ],
            ),
          ),
          Container(
            color: blBalanceSoft(tone),
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(afterLabel.toUpperCase(),
                          key: const Key('ca-after-label'),
                          style: Bl.tight(10.5, w: FontWeight.w700, c: tc, ls: 0.07)),
                      Text(blAccountNote(owes, after),
                          key: const Key('ca-note'),
                          style: Bl.inter(11.5, c: tc)),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                        aft == BlBalanceState.settled
                            ? 'Settled'
                            : Money.inr(blBalanceAbs(after)),
                        key: const Key('ca-after'),
                        maxLines: 1,
                        style: Bl.tight(22, w: FontWeight.w700, c: tc, ls: -0.02)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
