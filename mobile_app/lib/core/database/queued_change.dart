// What a change waiting in the outbox is, in the shop's words: its name, what
// refusing it means, and what Discard really does.
//
// Every kind the phone can queue is listed here (rpc, row update, upsert,
// delete). A new kind that is not listed falls back to words that are true of
// any change: the server's copy stays as it is.
//
// Reads a job, changes nothing. The queue itself is in sync_service.dart.

import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/utils/money.dart';

class QueuedChange {
  /// "Marking bill SAL-7 as paid".
  final String title;

  /// "payment mark", for "Discard this ___?" and "Server refused the ___".
  final String noun;

  /// After "Refused by the server · ".
  final String effect;

  /// What Discard does when the server did not take the change.
  final String discardBody;

  /// Where to look when the reply was lost.
  final String lookIn;

  /// The thing the change is made to ("bill", "payment"), when it must exist.
  final String? target;

  final String? rpcName;
  final String? _discardTitle;

  const QueuedChange._({
    required this.title,
    required this.noun,
    required this.effect,
    required this.discardBody,
    required this.lookIn,
    this.target,
    this.rpcName,
    String? discardTitle,
  }) : _discardTitle = discardTitle;

  String get discardTitle => _discardTitle ?? 'Discard this $noun?';

  /// The words of the Discard question for this job, given what the server
  /// (or the lost reply) said last.
  String discardMessage(String? lastError) {
    final raw = lastError ?? '';
    if (_mayHaveLanded(raw)) {
      return 'The server may already have done this. If it did, that stays '
          'and Discard only clears the entry on this phone. If it did not: '
          '$discardBody';
    }
    if (target != null && _targetMissing(raw)) {
      return 'The server did not find this $target, so there is nothing to '
          'change there.${_isPaidMark ? ' $_checkPaid' : ''} Discard only '
          'clears the entry on this phone.';
    }
    return discardBody;
  }

  bool get _isPaidMark => noun == 'payment mark';
  static const _checkPaid =
      'If the money came, check the bill in the shop it was made in.';

  /// The first sending may have been recorded: the reply was lost.
  bool mayHaveLanded(String? lastError) => _mayHaveLanded(lastError ?? '');

  /// [names] is id → name for the products, customers and suppliers this
  /// phone knows. A name it does not know is left out, never guessed.
  factory QueuedChange.of({
    required String action,
    required String targetTable,
    required String? rpcName,
    required Map<String, dynamic> payload,
    Map<String, String> names = const {},
  }) {
    String s(Object? v) => (v ?? '').toString().trim();
    num? n(Object? v) => v is num ? v : num.tryParse(s(v));
    String money(Object? v) {
      final x = n(v);
      return x == null ? '' : ' of ${Money.inrExact(x)}';
    }

    String named(Object? id) => names[s(id)] ?? '';
    String tail(String word, String name) => name.isEmpty ? '' : ' $word $name';

    if (action == 'rpc') {
      final id = s(payload['p_id']);
      switch (rpcName) {
        case 'process_sale':
          return QueuedChange._(
            rpcName: rpcName,
            title: 'Bill $id',
            noun: 'sale',
            effect: 'not in the books',
            discardTitle: 'Discard bill $id?',
            discardBody: 'This sale will NOT be recorded: no stock moves and '
                'the customer\'s account is not changed. A payment mark or '
                'cancellation of this bill waiting on this phone is dropped '
                'with it. If the customer took the goods, ring the bill again.',
            lookIn: 'the sales list',
          );
        case 'void_sale':
          return QueuedChange._(
            rpcName: rpcName,
            title: cancellationTitle(id),
            noun: 'cancellation',
            effect: 'bill not cancelled',
            discardTitle: cancellationDiscardTitle,
            discardBody: cancellationDiscardBody(id),
            lookIn: 'the sales list',
            target: 'bill',
          );
        case 'settle_client_payment':
          return QueuedChange._(
            rpcName: rpcName,
            title: 'Collection${money(payload['p_amount'])}'
                '${tail('from', named(payload['p_client_id']))}',
            noun: 'collection',
            effect: 'not in the books',
            discardBody: 'This payment will NOT be recorded: what the customer '
                'owes and your cash or bank stay as they are. If you took the '
                'money, record it again.',
            lookIn: 'the customer\'s statement',
          );
        case 'edit_client_payment':
          return QueuedChange._(
            rpcName: rpcName,
            title: 'Change to payment ${s(payload['p_payment_id'])}'
                '${n(payload['p_amount']) == null ? '' : ' (to ${Money.inrExact(n(payload['p_amount'])!)})'}',
            noun: 'change to a payment',
            effect: 'payment not changed',
            discardBody: 'The payment stays in your books as it was before '
                'this change. Only the change waiting on this phone is dropped.',
            lookIn: 'the customer\'s statement',
            target: 'payment',
          );
        case 'delete_client_payment':
          return QueuedChange._(
            rpcName: rpcName,
            title: 'Deleting payment ${s(payload['p_payment_id'])}',
            noun: 'deletion',
            effect: 'payment not deleted',
            discardBody: 'The payment stays in your books and still counts for '
                'the customer. Only the request to delete it is dropped.',
            lookIn: 'the customer\'s statement',
            target: 'payment',
          );
        case 'process_purchase':
          return QueuedChange._(
            rpcName: rpcName,
            title: 'Purchase${money(payload['p_total_amount'])}'
                '${tail('·', named(payload['p_product_id']))}',
            noun: 'purchase',
            effect: 'not in the books',
            discardBody: 'This item will NOT be recorded as bought: no stock '
                'is added and the supplier\'s account is not changed. Other '
                'items of the same bill are separate and are not touched. If '
                'the goods came in, enter it again.',
            lookIn: 'Stock History',
          );
        case 'adjust_inventory_atomic':
          final by = n(payload['p_amount']);
          final change = by == null ? '' : ' of ${by > 0 ? '+' : ''}${_plain(by)}';
          return QueuedChange._(
            rpcName: rpcName,
            title: 'Stock change$change'
                '${tail('·', named(payload['p_product_id']))}',
            noun: 'stock change',
            effect: 'stock not changed',
            discardBody: 'The shop\'s stock stays as it is on the server; this '
                'change is not applied. This phone may show the changed '
                'number until it reads the product again.',
            lookIn: 'Stock History',
          );
      }
    }

    if (action == 'update') {
      final id = s(payload['id']);
      final fields = payload['fields'] is Map ? payload['fields'] as Map : const {};
      if (targetTable == 'sales') {
        if (fields['paymentStatus'] == 'PAID') {
          return QueuedChange._(
            title: 'Marking bill $id as paid',
            noun: 'payment mark',
            effect: 'bill not marked paid',
            discardBody: 'Bill $id stays in your books as it is and is NOT '
                'marked paid. It keeps showing the amount due. If the money '
                'came, press Collect on the bill in Sales and record it there.',
            lookIn: 'the sales list',
            target: 'bill',
          );
        }
        if (fields.length == 1 && fields.containsKey('amount_received')) {
          return QueuedChange._(
            title: 'Amount received on bill $id'
                '${n(fields['amount_received']) == null ? '' : ' (${Money.inrExact(n(fields['amount_received'])!)})'}',
            noun: 'amount received',
            effect: 'amount received not saved',
            discardBody: 'Bill $id stays in your books, and its total and what '
                'is paid on it do not change. Only the amount the customer '
                'handed over is dropped, so a receipt printed later may not '
                'show it.',
            lookIn: 'the sales list',
            target: 'bill',
          );
        }
        return QueuedChange._(
          title: 'Change to bill $id',
          noun: 'change',
          effect: 'bill not changed',
          discardBody: 'Bill $id stays in your books as it was before this '
              'change. Only the change waiting on this phone is dropped.',
          lookIn: 'the sales list',
          target: 'bill',
        );
      }
      if (targetTable == 'suppliers' && fields.length == 1 && fields.containsKey('gstin')) {
        return QueuedChange._(
          title: 'GSTIN${tail('of', named(id))}',
          noun: 'GSTIN',
          effect: 'GSTIN not saved',
          discardBody: 'The supplier stays, with the GSTIN they had before. '
              'Only the number typed on this phone is dropped.',
          lookIn: 'the supplier\'s page',
          target: 'supplier',
        );
      }
    }

    if (action == 'upsert') {
      final name = s(payload['name']);
      QueuedChange details(String what, String extra) => QueuedChange._(
            title: '${what[0].toUpperCase()}${what.substring(1)}'
                '${name.isEmpty ? '' : ' $name'}',
            noun: what,
            effect: 'details not saved',
            discardBody: 'What was typed for this $what is not saved. If the '
                '$what is new, it is not added to the shop. If it was there '
                'already, it stays with its old details.$extra',
            lookIn: 'the $what list',
          );
      switch (targetTable) {
        case 'clients':
          return details('customer', '');
        case 'suppliers':
          return details('supplier', '');
        case 'vehicles':
          return details('vehicle', '');
        case 'products':
          return details('product',
              ' This phone may show what was typed until it reads the product again.');
        case 'expenses':
          final cat = s(payload['category']);
          return QueuedChange._(
            title: 'Expense${money(payload['amount'])}${cat.isEmpty ? '' : ' · $cat'}',
            noun: 'expense',
            effect: 'not in the books',
            discardBody: 'This expense will NOT be recorded. If the money was '
                'spent, enter it again.',
            lookIn: 'the expense list',
          );
        case 'product_batches':
          final on = s(payload['expiry_date']);
          return QueuedChange._(
            title: 'Expiry date${on.isEmpty ? '' : ' $on'}'
                '${tail('·', named(payload['product_id']))}',
            noun: 'expiry date',
            effect: 'expiry date not saved',
            discardBody: 'The purchase is a separate entry and is not touched. '
                'Only the expiry date of this item is dropped.',
            lookIn: 'the product\'s page',
          );
      }
    }

    if (action == 'delete' && targetTable == 'products') {
      final name = named(payload['id']);
      return QueuedChange._(
        title: 'Deleting product ${name.isEmpty ? s(payload['id']) : name}',
        noun: 'deletion',
        effect: 'product not deleted',
        discardBody: 'The product stays in the shop. Only the request to '
            'delete it is dropped. It may stay missing on this phone until '
            'the phone reads the product list again.',
        lookIn: 'the product list',
        target: 'product',
      );
    }

    return QueuedChange._(
      rpcName: rpcName,
      title: 'Change',
      noun: 'change',
      effect: 'not saved',
      discardBody: 'This change is not saved. What the shop already has on the '
          'server stays as it is.',
      lookIn: 'the app',
    );
  }

  /// Why the server refused it and what to do, without the database's words.
  RefusalInfo refusal(String? lastError) {
    final raw = lastError ?? '';
    if (raw.contains('has no assigned tenant')) {
      return const RefusalInfo(
          'Login has no shop',
          'This login is not linked to a shop, so the server did not take it.',
          'Sign in with the login of the shop it was made in, then tap Retry.');
    }
    if (rpcName == 'void_sale') return describeRefusal(raw, rpcName: rpcName);
    if (_mayHaveLanded(raw)) {
      return RefusalInfo(
        'May already be recorded',
        'The phone lost the reply, so it cannot tell whether the $noun went through.',
        'Look in $lookIn. $_landedOrNot It is never sent again on its own.',
      );
    }
    // These have their own words, written for a bill or a purchase.
    if ((rpcName == 'process_sale' && _saleMarker.hasMatch(raw)) ||
        (rpcName == 'process_purchase' && _purchaseMarker.hasMatch(raw))) {
      return describeRefusal(raw, rpcName: rpcName);
    }
    if (raw.contains('Access denied') ||
        raw.contains('42501') ||
        raw.contains('permission denied')) {
      return RefusalInfo('Not allowed', 'This login may not do this.',
          'Sign in as the owner or an allowed staff member, then tap Retry.');
    }
    if (raw.contains('PGRST202') || raw.contains('PGRST203') || raw.contains('PGRST204')) {
      return const RefusalInfo(
          'App and server out of step',
          'The server could not match this request.',
          'Update the app, then tap Retry. Do not discard: it is kept safely '
              'on this phone.');
    }
    if (target != null && _targetMissing(raw)) {
      return RefusalInfo(
          'Not found on the server',
          'The server did not find this $target. It may have been deleted, or '
              'this login may not change it.',
          'Look in $lookIn. ${_isPaidMark ? '$_checkPaid ' : ''}If there is '
              'nothing left to change, tap Discard.');
    }
    return RefusalInfo('Server refused the $noun', _reason(raw),
        'Fix the cause and tap Retry, or tap Discard.');
  }

  /// How to tell, after a lost reply, whether it went through.
  String get _landedOrNot {
    if (noun == 'deletion') {
      return 'If the $target is gone, tap Discard. If it is still there, tap Retry.';
    }
    if (target != null) {
      return 'If the $target shows the change, tap Discard. If it does not, tap Retry.';
    }
    return 'If it is there, tap Discard. If it is not, tap Retry.';
  }

  static final _saleMarker = RegExp(
      'NEGATIVE_STOCK_BLOCKED|CREDIT_LIMIT_EXCEEDED|PLAN_BILL_LIMIT|PLAN_USER_LIMIT');
  static final _purchaseMarker = RegExp(
      'PURCHASE_ROUND_OFF_TOO_BIG|PURCHASE_TOTAL_MISMATCH|PURCHASE_EDIT_NEEDS_UPDATE');

  /// A lost reply, or a purchase whose own id is already taken: in both cases
  /// the first sending may have been recorded.
  static bool _mayHaveLanded(String raw) =>
      raw.contains('Unconfirmed') || raw.contains('purchases_pkey');

  static bool _targetMissing(String raw) =>
      raw.contains('ZERO_ROWS') ||
      RegExp(r'message:\s*(Sale|Receipt) .* not found').hasMatch(raw);

  /// A sentence written for the shop is raised as P0001 or 22023. Anything
  /// else is the database's own wording and is not shown.
  static String _reason(String raw) {
    final code = RegExp(r'code:\s*([A-Za-z0-9_]+)').firstMatch(raw)?.group(1);
    if (code == 'P0001' || code == '22023') {
      final msg = serverSentence(raw);
      if (msg.isNotEmpty) return msg;
    }
    if (code == '23505') return 'The shop already has an entry with the same details.';
    if (code == '23503') return 'Something it belongs to is not on the server.';
    return 'The server could not save it.';
  }

  static String _plain(num v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString();
}
