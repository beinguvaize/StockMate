import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/supabase/client.dart';

// A normal build passes no --dart-define, so it must get exactly the
// production project it always had. If this fails, a plain `flutter build`
// would ship pointed somewhere else.
void main() {
  test('defaults are the production project, unchanged', () {
    expect(SupabaseConfig.url, 'https://lmviftlynuhopzmvaxeu.supabase.co');
    expect(
      SupabaseConfig.anonKey,
      'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImxtdmlmdGx5bnVob3B6bXZheGV1Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzMzMDUxMzEsImV4cCI6MjA4ODg4MTEzMX0.DX0HpM6jEYZrRx8Nl8mZxvTjvvMIY2AneJgnkS-e1xA',
    );
    expect(SupabaseConfig.url, SupabaseConfig.prodUrl);
    expect(SupabaseConfig.anonKey, SupabaseConfig.prodAnonKey);
  });

  test('a normal build is not a test build', () {
    expect(SupabaseConfig.isTestBuild, isFalse);
  });
}
