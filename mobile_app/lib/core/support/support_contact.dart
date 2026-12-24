// Where a stuck user reaches a human. The web keeps the one support contact
// in src/lib/support.js (onboarding, error states, Settings); the phone uses
// the same number. test/support_contact_test.dart fails if they drift.

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// Digits only, country code first (wa.me rejects '+', spaces and dashes).
const kSupportWhatsApp = '19029191716';
const kSupportWhatsAppDisplay = '+1 902 919 1716';
const kSupportName = 'Uvaize';

/// A WhatsApp chat with support, optionally with the first message filled in.
Uri supportWhatsAppUri([String message = '']) => Uri.parse(
    'https://wa.me/$kSupportWhatsApp${message.isEmpty ? '' : '?text=${Uri.encodeComponent(message)}'}');

/// Opens the chat. If WhatsApp cannot be opened, says the number instead of
/// failing silently.
Future<void> openSupportWhatsApp(BuildContext context, [String message = '']) async {
  var ok = false;
  try {
    ok = await launchUrl(supportWhatsAppUri(message), mode: LaunchMode.externalApplication);
  } catch (e) {
    debugPrint('[support] WhatsApp could not be opened: $e');
  }
  if (!ok && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
      key: const Key('support-not-opened'),
      content: Text('WhatsApp could not be opened. Message $kSupportName on $kSupportWhatsAppDisplay.'),
      duration: const Duration(seconds: 8),
    ));
  }
}
