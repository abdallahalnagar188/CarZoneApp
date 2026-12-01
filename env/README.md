# Build environments

**Public values only.** Everything in this folder is compiled into the app and can be
read by anyone who has the apk, so only values that are public by design belong here:
the project URL, the publishable key (`sb_publishable_…`) and the share-link base. A
secret, a `service_role` key or a Vault value must never be added — the publishable key
is safe because every table is behind RLS.

| File | Supabase project | Share link |
|---|---|---|
| `stage.json` | `tbcmgdwzarfdgzzmmele` (the project today's store builds use) | `<stage>/functions/v1/share-wash` |
| `production.json` | `euvtntyurffaeetyifrz` (washup.eg account) | `<prod>/functions/v1/share-wash` |

| Key | Used by |
|---|---|
| `SUPABASE_URL` | `SupabaseConstants.supabaseUrl` — the Supabase client, the REST calls in `dio_helper`, and the Android App Links host (`manifestPlaceholders`, `android/app/build.gradle.kts`) |
| `SUPABASE_PUBLISHABLE_KEY` | `SupabaseConstants.supabasePublishableKey` — `Supabase.initialize` and the `apikey` header |
| `SHARE_BASE_URL` | `SupabaseConstants.shareBaseUrl` — the link "share this wash" produces |

Pick one with `--dart-define-from-file=env/<env>.json`; the build commands are in the
top-level `README.md`. Without the flag everything builds against **stage**, so
`flutter run`, `flutter test` and CI behave exactly as they did before this folder
existed. Both environments use the same Firebase project (`chatapp-188`), so
`google-services.json` / `GoogleService-Info.plist` are unchanged.
