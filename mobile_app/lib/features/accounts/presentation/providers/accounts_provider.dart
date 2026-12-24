import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/shop_time.dart';

class AccountModel {
  final String id;
  final String name;
  final String type; // CASH, BANK, UPI, LOAN
  final double balance;
  final bool isDefault;
  final String? upiId;
  final String? linkedBankAccountId;
  /// UPI handles of linked UPI accounts folded into this bank card (web parity).
  final List<String> linkedUpiHandles;

  const AccountModel({
    required this.id,
    required this.name,
    required this.type,
    required this.balance,
    required this.isDefault,
    this.upiId,
    this.linkedBankAccountId,
    this.linkedUpiHandles = const [],
  });

  AccountModel copyWith({double? balance, List<String>? linkedUpiHandles}) => AccountModel(
        id: id, name: name, type: type,
        balance: balance ?? this.balance,
        isDefault: isDefault, upiId: upiId,
        linkedBankAccountId: linkedBankAccountId,
        linkedUpiHandles: linkedUpiHandles ?? this.linkedUpiHandles,
      );
}

/// The accounts with their balances. The server adds the cash book up
/// (get_account_balances): a read of the rows themselves stops at 1,000, and a
/// balance of part of them is wrong. A failed read is an error, never an empty
/// list or a short balance.
final accountsProvider = FutureProvider<List<AccountModel>>((ref) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return [];
  final accountRows = await supabase
      .from('accounts')
      .select('id, name, type, is_default, upi_id, linked_bank_account_id')
      .eq('tenant_id', ctx.tenantId)
      .isFilter('deleted_at', null)
      .order('is_default', ascending: false)
      .order('name');
  final accounts = (accountRows as List).cast<Map<String, dynamic>>();
  if (accounts.isEmpty) return [];

  final res = await supabase.rpc('get_account_balances', params: {
    'p_tenant_id': ctx.tenantId,
    'p_today': shopNow().toIso8601String().substring(0, 10),
  });
  final balances = <String, double>{
    for (final a in ((res as Map)['accounts'] as List))
      a['id'] as String: (a['balance'] as num).toDouble(),
  };

  return [
    for (final r in accounts)
      AccountModel(
        id: r['id'] as String,
        name: r['name'] as String? ?? '',
        type: (r['type'] as String? ?? 'CASH').toUpperCase(),
        // An account the answer does not carry is not shown as its opening
        // figure: it is read again.
        balance: balances[r['id']] ??
            (throw StateError('No balance for account ${r['id']}')),
        isDefault: r['is_default'] as bool? ?? false,
        upiId: r['upi_id'] as String?,
        linkedBankAccountId: r['linked_bank_account_id'] as String?,
      ),
  ];
});


/// Web-parity display merge: UPI accounts linked to a bank are payment
/// handles, not money stores — fold each one's balance into its bank card
/// and surface the handle as a badge. Use for DISPLAY ONLY (the Accounts
/// screen); checkout tiles need the raw list so UPI stays selectable.
List<AccountModel> mergeLinkedUpiForDisplay(List<AccountModel> accounts) {
  final linkedUpi =
      accounts.where((a) => a.type == 'UPI' && a.linkedBankAccountId != null).toList();
  if (linkedUpi.isEmpty) return accounts;
  return accounts
      .where((a) => !(a.type == 'UPI' && a.linkedBankAccountId != null))
      .map((a) {
    final mine = linkedUpi.where((u) => u.linkedBankAccountId == a.id).toList();
    if (mine.isEmpty) return a;
    final folded = mine.fold<double>(0, (s, u) => s + u.balance);
    return a.copyWith(
      balance: a.balance + folded,
      linkedUpiHandles: mine.map((u) => u.upiId ?? u.name).toList(),
    );
  }).toList();
}
