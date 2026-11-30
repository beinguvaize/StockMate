// Every sentence of the two sync settings, as drawn on the canvas
// (sync-01 … sync-12). The app has no localisation mechanism yet; strings
// live as constants beside the feature (like kSettleNotRecorded in ids.dart),
// so they are in one place when one arrives. Proper Case does not apply.

import 'package:mobile_app/core/sync/sync_modes.dart';

class SyncStrings {
  SyncStrings._();

  // Settings rows
  static const syncRow = 'Sync with server';
  static const sendRow = 'Send my bills';
  static const newBadge = 'New';
  static const setByOwner = 'set by the owner';
  static const askOwner = 'Ask the owner to change this.';

  // Sync sheet
  static const syncIntro =
      'How often this phone brings in changes made by other staff and the web.';
  static const live = 'Live';
  static const liveLocked =
      'Locked for now. Changes from other staff arrive at the next update.';
  static const recommended = 'Recommended';
  static const syncHourWarnBold =
      'Stock and bills from other staff can be up to an hour old on this phone.';
  static const syncHourWarnRest =
      ' Check stock before promising a customer, or pull down to refresh.';
  static const syncNoteBold = 'Your own bills are always saved to the server straight away.';
  static const syncNoteRest = ' Pull down on any screen to get the latest at once.';
  static const syncNoteBatchBold =
      'Your own bills are saved on this phone at once and sent to the server as set in Send my bills.';

  static String syncLabel(SyncMode m) => switch (m) {
        SyncMode.live => live,
        SyncMode.tenMinutes => 'Every 10 minutes',
        SyncMode.hour => 'Every hour',
        SyncMode.manual => 'Only when I pull down to refresh',
      };

  static String syncLine(SyncMode m) => switch (m) {
        SyncMode.live => liveLocked,
        SyncMode.tenMinutes => 'Stock and bills from other staff are at most 10 minutes old.',
        SyncMode.hour => 'Stock and bills from other staff can be up to an hour old.',
        SyncMode.manual => 'Nothing comes in until you pull down on a screen.',
      };

  // Send-bills sheet
  static const sendIntro = 'When bills made on this phone go to the server.';
  static const safest = 'Safest';
  static const sendNoteBold = 'Bills waiting to be sent are kept on this phone only.';

  static String sendLabel(SendBillsMode m) => switch (m) {
        SendBillsMode.atOnce => 'At once',
        SendBillsMode.tenMinutes => 'Every 10 minutes',
        SendBillsMode.hour => 'Every hour',
        SendBillsMode.endOfDay => 'At the end of the day (when I tap Send)',
      };

  /// The short value under the Settings row.
  static String sendValue(SendBillsMode m) => switch (m) {
        SendBillsMode.endOfDay => 'At the end of the day',
        _ => sendLabel(m),
      };

  static String sendLine(SendBillsMode m) => switch (m) {
        SendBillsMode.atOnce =>
          'Each bill goes to the server as soon as it is saved. Print and share work straight away.',
        SendBillsMode.tenMinutes => 'Bills wait on this phone and go together every 10 minutes.',
        SendBillsMode.hour => 'Bills wait on this phone and go together every hour.',
        SendBillsMode.endOfDay =>
          'Bills wait on this phone until you tap Send, for example at closing.',
      };

  /// The amber block for a batch mode (drawn for 10 minutes; the others
  /// follow the same three points).
  static List<String>? sendWarn(SendBillsMode m) => switch (m) {
        SendBillsMode.atOnce => null,
        SendBillsMode.tenMinutes => const [
            'Other phones, the web and stock are up to 10 minutes behind.',
            'A waiting bill cannot be printed or shared until it is sent.',
            'A lost or broken phone loses bills that were not sent.',
          ],
        SendBillsMode.hour => const [
            'Other phones, the web and stock are up to an hour behind.',
            'A waiting bill cannot be printed or shared until it is sent.',
            'A lost or broken phone loses bills that were not sent.',
          ],
        SendBillsMode.endOfDay => const [
            'Other phones, the web and stock are behind until you tap Send.',
            'A waiting bill cannot be printed or shared until it is sent.',
            'A lost or broken phone loses bills that were not sent.',
          ],
      };

  static String sendWarnTitle(SendBillsMode m) => 'With ${sendValue(m)}:';

  // Home header
  static String updatedAgo(int minutes) =>
      minutes < 1 ? 'Updated just now' : 'Updated $minutes min ago';
  static const refresh = 'Refresh';
  static const sendNow = 'Send now';
  static String billsWaiting(int n) => n == 1 ? '1 bill waiting' : '$n bills waiting';
  static String sendsIn(int minutes) =>
      minutes < 1 ? 'sends in under a minute' : 'sends in $minutes min';
  static const noInternet = 'no internet';
  static const notSentReason =
      'Some bills could not be sent. Check the internet and try again.';

  // Bill detail, waiting
  static const notSentYet = 'Not sent yet';
  static const savedOnPhone = 'Saved on this phone';
  static String sendsInSentence(int? minutes) => minutes == null
      ? 'Send now to print or share.'
      : '${minutes < 1 ? 'Sends in under a minute' : 'Sends in $minutes min'}. Send now to print or share.';
  static const gstAfterSend = 'Can be issued after the bill is sent';
  static const printShareLater = 'Print and share open once the bill is on the server.';
  static const print = 'Print';
  static const share = 'Share';

  // Sign-out / Close Day confirm
  static String notSentTitle(int n) => n == 1
      ? '1 bill has not been sent. Send it now?'
      : '$n bills have not been sent. Send them now?';
  static const notSentBodySignOut =
      'They are kept on this phone only. Send them before you sign out, so the web, stock and other phones have them.';
  static const notSentBodyCloseDay =
      'They are kept on this phone only. Send them before you close the day, so the day\'s totals have them.';
  static const billsWaitingLabel = 'Bills waiting';
  static const oldest = 'Oldest';
  static const notNow = 'Not now';
}
