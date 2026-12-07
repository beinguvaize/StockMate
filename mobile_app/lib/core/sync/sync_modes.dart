// The two shop-wide phone settings that decide how much the phone talks to
// the server. Pure values only (no Flutter, no Supabase), so the outbox, the
// pacer and the tests can all use them.
//
// Stored in the shop's `settings` table (key/value, like 'text_style'):
//   sync_mode        ten_minutes (default) | hour | manual | live (locked)
//   send_bills_mode  at_once (default) | ten_minutes | hour | end_of_day
// No row, or a value this version does not know, is the default.

/// How often the phone fetches other people's changes.
enum SyncMode { tenMinutes, hour, manual, live }

/// When SALES made on this phone are sent to the server. Everything else
/// (payments, purchases, expenses, returns, stock) is always sent at once.
enum SendBillsMode { atOnce, tenMinutes, hour, endOfDay }

const syncModeKey = 'sync_mode';
const sendBillsModeKey = 'send_bills_mode';

/// Live updates are not offered yet. A stored 'live' is treated as
/// ten_minutes and the phone opens no realtime connection. Unlocking later
/// is this flag; the live code path is kept and tested.
const bool kLiveSyncLocked = true;

const SyncMode kDefaultSyncMode = SyncMode.tenMinutes;
const SendBillsMode kDefaultSendBillsMode = SendBillsMode.atOnce;

String _norm(Object? v) => (v ?? '').toString().trim().toLowerCase();

SyncMode parseSyncMode(Object? v) => switch (_norm(v)) {
      'ten_minutes' => SyncMode.tenMinutes,
      'hour' => SyncMode.hour,
      'manual' => SyncMode.manual,
      'live' => SyncMode.live,
      _ => kDefaultSyncMode,
    };

SendBillsMode parseSendBillsMode(Object? v) => switch (_norm(v)) {
      'at_once' => SendBillsMode.atOnce,
      'ten_minutes' => SendBillsMode.tenMinutes,
      'hour' => SendBillsMode.hour,
      'end_of_day' => SendBillsMode.endOfDay,
      _ => kDefaultSendBillsMode,
    };

String syncModeValue(SyncMode m) => switch (m) {
      SyncMode.tenMinutes => 'ten_minutes',
      SyncMode.hour => 'hour',
      SyncMode.manual => 'manual',
      SyncMode.live => 'live',
    };

String sendBillsModeValue(SendBillsMode m) => switch (m) {
      SendBillsMode.atOnce => 'at_once',
      SendBillsMode.tenMinutes => 'ten_minutes',
      SendBillsMode.hour => 'hour',
      SendBillsMode.endOfDay => 'end_of_day',
    };

/// The mode the phone actually runs: a stored Live while Live is locked
/// runs as every 10 minutes.
SyncMode effectiveSyncMode(SyncMode stored, {bool liveLocked = kLiveSyncLocked}) =>
    stored == SyncMode.live && liveLocked ? SyncMode.tenMinutes : stored;

/// The interval between automatic sends, or null when bills are only sent on
/// request (end_of_day) or never held (at_once).
Duration? sendInterval(SendBillsMode m) => switch (m) {
      SendBillsMode.tenMinutes => const Duration(minutes: 10),
      SendBillsMode.hour => const Duration(hours: 1),
      SendBillsMode.atOnce || SendBillsMode.endOfDay => null,
    };

/// The shop's two values as read (cached or from the server).
class ShopSyncSettings {
  const ShopSyncSettings({
    this.storedSyncMode = kDefaultSyncMode,
    this.sendBillsMode = kDefaultSendBillsMode,
    this.liveLocked = kLiveSyncLocked,
  });

  factory ShopSyncSettings.fromValues(Object? syncMode, Object? sendBills,
          {bool liveLocked = kLiveSyncLocked}) =>
      ShopSyncSettings(
        storedSyncMode: parseSyncMode(syncMode),
        sendBillsMode: parseSendBillsMode(sendBills),
        liveLocked: liveLocked,
      );

  static const defaults = ShopSyncSettings();

  /// What is in the settings row (may be Live).
  final SyncMode storedSyncMode;
  final SendBillsMode sendBillsMode;
  final bool liveLocked;

  /// For the UI: Live is shown but cannot be chosen.
  bool get isLiveLocked => liveLocked;

  /// What the phone runs.
  SyncMode get syncMode => effectiveSyncMode(storedSyncMode, liveLocked: liveLocked);

  bool get holdsBills => sendBillsMode != SendBillsMode.atOnce;

  @override
  bool operator ==(Object other) =>
      other is ShopSyncSettings &&
      other.storedSyncMode == storedSyncMode &&
      other.sendBillsMode == sendBillsMode &&
      other.liveLocked == liveLocked;

  @override
  int get hashCode => Object.hash(storedSyncMode, sendBillsMode, liveLocked);

  @override
  String toString() =>
      'ShopSyncSettings(${syncModeValue(storedSyncMode)}→${syncModeValue(syncMode)}, '
      '${sendBillsModeValue(sendBillsMode)})';
}
