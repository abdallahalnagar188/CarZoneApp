// The stage/production build switch (env/*.json + --dart-define-from-file).
// Nothing here fails a build: it fails on a phone, against the wrong database, or by
// shipping a key that should never leave the server. So it is guarded here.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:washup/core/constance/supabase_constants.dart';

const _keys = ['SUPABASE_URL', 'SUPABASE_PUBLISHABLE_KEY', 'SHARE_BASE_URL'];

/// Empty unless this very test run was given --dart-define-from-file. The two tests
/// that check "no flag means stage" only mean anything without it; that is how CI and
/// a plain `flutter test` run, so the default stays guarded either way.
const _definedUrl = String.fromEnvironment('SUPABASE_URL');

Map<String, dynamic> _env(String name) =>
    jsonDecode(File('env/$name.json').readAsStringSync()) as Map<String, dynamic>;

void main() {
  final stage = _env('stage');
  final production = _env('production');

  test('both environments define the same public values', () {
    for (final env in {'stage': stage, 'production': production}.entries) {
      for (final key in _keys) {
        expect(env.value[key], isA<String>(),
            reason: '${env.key}.json is missing $key, so that build would fall back to stage');
        expect(env.value[key] as String, isNotEmpty, reason: '${env.key}.json: $key is empty');
      }
      expect(env.value.keys, unorderedEquals(_keys),
          reason: '${env.key}.json has a key the app does not read (or is missing one)');
    }
  });

  test('no define carries a secret', () {
    // Everything in env/ is compiled into the apk. Only the publishable key belongs
    // there: a service_role key, a sb_secret_… key or a signing JWT must never appear.
    for (final env in {'stage': stage, 'production': production}.entries) {
      final text = env.value.values.join(' ');
      expect(text, isNot(contains('service_role')), reason: '${env.key}.json');
      expect(text, isNot(contains('sb_secret')), reason: '${env.key}.json');
      expect(text, isNot(contains('eyJ')), reason: '${env.key}.json holds a JWT');
      expect(env.value['SUPABASE_PUBLISHABLE_KEY'] as String, startsWith('sb_publishable_'),
          reason: '${env.key}.json: only a publishable key may be built into the app');
    }
  });

  test('stage is the default: no flag builds exactly what the store has today',
      skip: _definedUrl.isEmpty ? null : 'this run passed --dart-define-from-file', () {
    // A build with no --dart-define-from-file must equal env/stage.json.
    expect(SupabaseConstants.supabaseUrl, stage['SUPABASE_URL']);
    expect(SupabaseConstants.supabasePublishableKey, stage['SUPABASE_PUBLISHABLE_KEY']);
    expect(SupabaseConstants.shareBaseUrl, stage['SHARE_BASE_URL']);
  });

  test('each environment shares through its own project', () {
    for (final env in {'stage': stage, 'production': production}.entries) {
      expect(env.value['SHARE_BASE_URL'],
          '${env.value['SUPABASE_URL']}/functions/v1/share-wash',
          reason: '${env.key}.json would share links that open the other database');
    }
    expect(stage['SUPABASE_URL'], isNot(production['SUPABASE_URL']));
    expect(stage['SUPABASE_PUBLISHABLE_KEY'], isNot(production['SUPABASE_PUBLISHABLE_KEY']));
  });

  test('a --dart-define-from-file build reaches the app',
      skip: _definedUrl.isEmpty ? 'run with --dart-define-from-file to check this' : null, () {
    // Proves the flag is not silently ignored: run the suite with env/production.json
    // and every value must be the production one, the share link included.
    expect(SupabaseConstants.supabaseUrl, _definedUrl);
    expect(SupabaseConstants.supabaseUrl, production['SUPABASE_URL']);
    expect(SupabaseConstants.supabasePublishableKey, production['SUPABASE_PUBLISHABLE_KEY']);
    expect(SupabaseConstants.shareBaseUrl, production['SHARE_BASE_URL']);
    expect(SupabaseConstants.supabaseUrl, isNot(stage['SUPABASE_URL']),
        reason: 'pass env/production.json: a stage value here means the flag did nothing');
  });

  test('the Android App Links host follows the same define', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();

    // No project host may be hard-coded in the manifest any more.
    expect(manifest, isNot(contains('.supabase.co')),
        reason: 'the HTTPS intent filter would stay on one project whatever the build');
    expect(manifest, contains(r'android:host="${supabaseHost}"'));
    expect(gradle, contains('manifestPlaceholders["supabaseHost"]'));
    expect(gradle, contains('dart-defines'),
        reason: 'the placeholder must come from the build\'s SUPABASE_URL');

    // Gradle's fallback, used when no define is passed, is the stage host.
    final fallback = RegExp(r'val stageSupabaseHost = "([^"]+)"').firstMatch(gradle)?.group(1);
    expect(fallback, Uri.parse(stage['SUPABASE_URL'] as String).host,
        reason: 'Gradle and Dart must fall back to the same project when no define is passed');

    // The host always follows SUPABASE_URL, whichever environment this run is on.
    final expectedHost =
        Uri.parse(_definedUrl.isEmpty ? stage['SUPABASE_URL'] as String : _definedUrl).host;
    expect(SupabaseConstants.supabaseHost, expectedHost);
  });
}
