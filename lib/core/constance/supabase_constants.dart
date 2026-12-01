/// The Supabase project this build talks to, and the public values that go with it.
///
/// All three are chosen at build time and default to **stage**, so `flutter run`,
/// `flutter test` and CI keep talking to `tbcmgdwzarfdgzzmmele` with no flag — today's
/// store builds behave exactly as they did. A production build passes
/// `--dart-define-from-file=env/production.json` (see `env/README.md`).
///
/// Only values that are public by design live here: every table is behind RLS and the
/// publishable key carries no privileges of its own. A secret or a `service_role` key
/// must never be added to this class or to `env/`.
class SupabaseConstants {
  /// Project URL, e.g. `https://tbcmgdwzarfdgzzmmele.supabase.co`.
  static const String supabaseUrl = String.fromEnvironment(
    'SUPABASE_URL',
    defaultValue: 'https://tbcmgdwzarfdgzzmmele.supabase.co',
  );

  /// Public API key (`sb_publishable_…`). Replaces the legacy anon JWT: the Supabase
  /// client and the `apikey` header both send this one.
  static const String supabasePublishableKey = String.fromEnvironment(
    'SUPABASE_PUBLISHABLE_KEY',
    defaultValue: 'sb_publishable_V2x5ol2_CW7z_cuLmpOv1g_UWn41sh7',
  );

  /// Base of the link "share this wash" produces: the `share-wash` edge function of
  /// this environment. Follows [supabaseUrl] unless the build overrides it.
  static const String shareBaseUrl = String.fromEnvironment(
    'SHARE_BASE_URL',
    defaultValue: '$supabaseUrl/functions/v1/share-wash',
  );

  /// Host of [supabaseUrl] — the Android App Links host, which
  /// `android/app/build.gradle.kts` feeds into the manifest from the same define.
  static String get supabaseHost => Uri.parse(supabaseUrl).host;

  /// Google Web Client ID from Google Cloud Console (OAuth 2.0 Client ID for Web Application)
  /// Configured in Supabase Dashboard -> Auth -> Providers -> Google.
  static const String googleWebClientId =
      '995916581459-633gqn8celnqlprln9ejt2oorblqiobl.apps.googleusercontent.com';

  /// Google iOS Client ID (OAuth 2.0 Client ID of type iOS, bundle id com.alnagar.washup).
  /// Leave empty until it exists: iOS then signs in through the browser instead.
  /// When set, ios/Runner/Info.plist must also list its reversed form
  /// (com.googleusercontent.apps.ID) under CFBundleURLSchemes, or Google
  /// Sign-In crashes the app. test/qa/ios_config_test.dart checks this.
  static const String googleIosClientId =
      '995916581459-16prakedukbmm60b8alm79009fkksv0l.apps.googleusercontent.com';

  /// Google Android Client ID from Google Cloud Console (OAuth 2.0 Client ID for Android)
  /// Linked to package name com.alnagar.washup and debug keystore SHA-1.
  static const String googleAndroidClientId =
      '995916581459-1pgjogapou9cdnfhhjs3bdki4vinqkgk.apps.googleusercontent.com';
}
