import 'package:supabase_flutter/supabase_flutter.dart';

class SupabaseConfig {
  // PROD — LedgeproProd
  // Build-time switch. A normal build passes nothing and gets these
  // production defaults, unchanged. A TEST build passes
  //   --dart-define=BL_SUPABASE_URL=... --dart-define=BL_SUPABASE_KEY=...
  //   --dart-define=BL_TEST_BUILD=true
  // to point at the dev project (see isTestBuild).
  static const String prodUrl = 'https://lmviftlynuhopzmvaxeu.supabase.co';
  static const String url =
      String.fromEnvironment('BL_SUPABASE_URL', defaultValue: prodUrl);
  static const String prodAnonKey = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImxtdmlmdGx5bnVob3B6bXZheGV1Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzMzMDUxMzEsImV4cCI6MjA4ODg4MTEzMX0.DX0HpM6jEYZrRx8Nl8mZxvTjvvMIY2AneJgnkS-e1xA';
  static const String anonKey =
      String.fromEnvironment('BL_SUPABASE_KEY', defaultValue: prodAnonKey);

  /// True only in a TEST build. Drives the TEST DATA banner and turns
  /// auto-update off, so a test install never fetches the real release.
  static const bool isTestBuild = bool.fromEnvironment('BL_TEST_BUILD');
  
  static Future<void> initialize() async {
    await Supabase.initialize(
      url: url,
      anonKey: anonKey,
      authOptions: const FlutterAuthClientOptions(
        authFlowType: AuthFlowType.pkce,
      ),
    );
  }
}

final supabase = Supabase.instance.client;

