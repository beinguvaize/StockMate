import 'dart:convert';

import 'package:mobile_app/core/database/database.dart' show SyncMutation;
import 'package:mobile_app/core/database/sync_service.dart' show JobStatus;
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';

/// The duplicate client warning (canvas "Duplicate client warning", option A).
///
/// A new client matches a live client of the same shop when
///   the name is equal after lower-casing, trimming and collapsing runs of
///   spaces ("ramesh  traders" = "Ramesh Traders"), or
///   the phone is equal on its last 10 digits ("+91 98450 61182" =
///   "9845061182"), checked only when the typed phone has 10 digits or more.
/// Deleted clients and other shops' clients never match, and nothing is
/// checked when a client is being edited.

/// One client the new one is compared with: from the phone's client list, or
/// still waiting in the send queue ([queuedAt] set).
class DupCandidate {
  final Client client;
  final String? tenantId;
  final bool deleted;

  /// When it was queued on this phone; null for a client the list holds.
  final DateTime? queuedAt;

  const DupCandidate(this.client,
      {this.tenantId, this.deleted = false, this.queuedAt});

  bool get waitingToSend => queuedAt != null;
}

class DupMatch {
  final DupCandidate candidate;
  final bool sameName;
  final bool samePhone;
  const DupMatch(this.candidate, {required this.sameName, required this.samePhone});

  Client get client => candidate.client;
  String get id => candidate.client.id;
}

/// Lower case, trimmed, runs of white space as one space.
String normaliseClientName(String? s) =>
    (s ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

/// The last 10 digits, or null when there are fewer than 10.
String? phoneKey(String? s) {
  final d = (s ?? '').replaceAll(RegExp(r'\D'), '');
  return d.length < 10 ? null : d.substring(d.length - 10);
}

/// The matches for a client being added, best first (name and phone, then
/// name, then phone), one per client id. Empty when [editing].
List<DupMatch> findDuplicateClients({
  required String name,
  required String phone,
  required String tenantId,
  required Iterable<DupCandidate> candidates,
  bool editing = false,
}) {
  if (editing) return const [];
  final n = normaliseClientName(name);
  final p = phoneKey(phone);
  if (n.isEmpty && p == null) return const [];
  final seen = <String>{};
  final out = <DupMatch>[];
  for (final c in candidates) {
    if (c.deleted) continue;
    if (c.tenantId != null && c.tenantId != tenantId) continue;
    if (!seen.add(c.client.id)) continue;
    final sameName = n.isNotEmpty && normaliseClientName(c.client.name) == n;
    final samePhone = p != null && phoneKey(c.client.phone) == p;
    if (sameName || samePhone) {
      out.add(DupMatch(c, sameName: sameName, samePhone: samePhone));
    }
  }
  int rank(DupMatch m) => (m.sameName && m.samePhone) ? 0 : (m.sameName ? 1 : 2);
  final indexed = out.asMap().entries.toList()
    ..sort((a, b) {
      final r = rank(a.value).compareTo(rank(b.value));
      return r != 0 ? r : a.key.compareTo(b.key);
    });
  return [for (final e in indexed) e.value];
}

/// The clients still waiting in the send queue, read from its rows (never
/// written). The last owed upsert of an id wins; an owed delete, or a payload
/// with deleted_at, marks it deleted. Ids in [listed] are left out: the list
/// already has that client, so it is not "waiting to send" as a new one.
List<DupCandidate> queuedClientCandidates(
    Iterable<SyncMutation> rows, {Set<String> listed = const {}}) {
  final byId = <String, DupCandidate>{};
  final ordered = rows.toList()..sort((a, b) => a.id.compareTo(b.id));
  for (final r in ordered) {
    if (r.targetTable != 'clients') continue;
    if (!JobStatus.owed.contains(r.status)) continue;
    final Map<String, dynamic> p;
    try {
      p = jsonDecode(r.payload) as Map<String, dynamic>;
    } catch (_) {
      continue;
    }
    final id = p['id']?.toString();
    if (id == null || id.isEmpty) continue;
    if (r.action == 'delete') {
      final prev = byId[id];
      if (prev != null) {
        byId[id] = DupCandidate(prev.client,
            tenantId: prev.tenantId, deleted: true, queuedAt: prev.queuedAt);
      }
      continue;
    }
    if (r.action != 'upsert') continue;
    final Client client;
    try {
      client = Client.fromJson({...p, 'outstanding_balance': p['outstanding_balance'] ?? 0});
    } catch (_) {
      continue;
    }
    final prev = byId[id];
    byId[id] = DupCandidate(
      client,
      tenantId: p['tenant_id']?.toString(),
      deleted: p['deleted_at'] != null,
      // When the client was first added on this phone.
      queuedAt: prev?.queuedAt ?? r.createdAt,
    );
  }
  return [
    for (final c in byId.values)
      if (!listed.contains(c.client.id)) c,
  ];
}

/// "98450 61182" for a 10 digit number; anything else as typed.
String showPhone(String? s) {
  final t = (s ?? '').trim();
  final d = t.replaceAll(RegExp(r'\D'), '');
  if (d.length == 10 && RegExp(r'^[\d\s]+$').hasMatch(t)) {
    return '${d.substring(0, 5)} ${d.substring(5)}';
  }
  return t;
}

/// "just now", "1 minute ago", "2 minutes ago", "3 hours ago", "2 days ago".
String addedAgo(DateTime at, DateTime now) {
  final d = now.difference(at);
  if (d.inMinutes < 1) return 'just now';
  String n(int v, String u) => v == 1 ? '1 $u ago' : '$v ${u}s ago';
  if (d.inHours < 1) return n(d.inMinutes, 'minute');
  if (d.inDays < 1) return n(d.inHours, 'hour');
  return n(d.inDays, 'day');
}
