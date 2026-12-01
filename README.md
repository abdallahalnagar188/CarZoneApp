# WASH UP (customer app)

Flutter app for WASH UP customers. The database and the edge functions it talks to live in
`supabase/` (the only schema history of the WASH UP database — see `supabase/README.md`).

## Environments

The app builds against either Supabase project with no code edit. The values come from
`env/stage.json` / `env/production.json` (public values only — a secret or a
`service_role` key never goes in there; see `env/README.md`):

| Environment | Supabase project | Portal behind it |
|---|---|---|
| **stage** (default) | `tbcmgdwzarfdgzzmmele` | `washup-vendor.vercel.app` |
| **production** | `euvtntyurffaeetyifrz` (washup.eg account) | `washup-partners.vercel.app` |

Three defines are read: `SUPABASE_URL`, `SUPABASE_PUBLISHABLE_KEY` and `SHARE_BASE_URL`.
`SUPABASE_URL` also feeds the Android App Links host into `AndroidManifest.xml` through a
`manifestPlaceholder` (`android/app/build.gradle.kts`), so an HTTPS share link opens the app
of the matching environment. The OAuth callback stays `washup://login-callback` in both.

Without `--dart-define-from-file` everything is **stage**: `flutter run`, `flutter test`, CI
and today's store builds are unchanged. `test/qa/env_config_test.dart` guards that.

Both environments share one application id / bundle id (`com.alnagar.washup`) and one Firebase
project (`chatapp-188`), so `google-services.json` and `GoogleService-Info.plist` stay as they
are — and a stage build and a production build cannot sit on one phone at the same time.

## Run

```bash
flutter pub get
```

```bash
flutter run --dart-define-from-file=env/stage.json
```

```bash
flutter run --dart-define-from-file=env/production.json
```

## Build

Android, stage:

```bash
flutter build apk --release --dart-define-from-file=env/stage.json
```

```bash
flutter build appbundle --release --dart-define-from-file=env/stage.json
```

Android, production:

```bash
flutter build apk --release --dart-define-from-file=env/production.json
```

```bash
flutter build appbundle --release --dart-define-from-file=env/production.json
```

iOS (Codemagic builds and uploads the archive; add the same flag to its build command there):

```bash
flutter build ipa --release --dart-define-from-file=env/stage.json
```

```bash
flutter build ipa --release --dart-define-from-file=env/production.json
```

A release build needs the upload key in `android/key.properties` (GAP-056). Shorebird patches
carry the same flag:

```bash
shorebird patch android --dart-define-from-file=env/stage.json
```

## Checks

```bash
flutter analyze
```

```bash
flutter test --exclude-tags live
```

## CI

`.github/workflows/ci.yml` (GAP-055) runs on every pull request and on pushes to `master` / `ebrahim`:
`flutter pub get` → `flutter analyze` → `flutter test --exclude-tags live`, with the Flutter pinned in
`shorebird.yml` and `codemagic.yaml` (3.47.7; `test/qa/ci_flutter_version_test.dart` keeps the three equal).
No secrets. Tests tagged `live` (`dart_test.yaml`) call the deployed Supabase project and are left out of CI;
run them by hand with `flutter test --tags live`. Builds and releases stay in `shorebird.yml` / Codemagic.
