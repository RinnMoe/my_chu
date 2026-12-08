# Android Build Configuration

This directory stores **public** `--dart-define-from-file` templates for local builds. Never commit `.local/` files, signing keystores, or private keys.

## Templates

- `config/upgradelink.example.json` → `.local/upgradelink.json`:
  - Legacy key names (`MYCHU_UPGRADELINK_BASE_URL`, `MYCHU_UPGRADELINK_APK_KEY`) consumed by the self-hosted update service (`https://mychu.rinn.moe/update`).
  - `MYCHU_UPGRADELINK_APK_KEY` is required for Debug and Official Release builds (omit or use Preview channel to disable update checks).
- `config/supabase.example.json` → `.local/supabase.json`:
  - Optional overrides for `MYCHU_SUPABASE_URL` and `MYCHU_SUPABASE_PUBLISHABLE_KEY`.
  - Production defaults are compiled into `lib/services/supabase/supabase_project_defaults.dart`.
  - Never put `service_role` or any private secret key in client configuration; `scripts/validate_supabase_build_config.dart` rejects private keys.
  - To keep non-policy remote services disabled during local builds, pass `--dart-define=MYCHU_SUPABASE_URL=`.

## Additional Build Defines & Environment Variables

- `MAPBOX_DOWNLOADS_TOKEN`: Mapbox `sk.*` downloads secret used only by Gradle to fetch the native Mapbox SDK (never bundled into the app).
- `MAPBOX_PUBLIC_ACCESS_TOKEN`: Mapbox public `pk.*` token passed via environment variable, Gradle properties, or `--dart-define`. Required for Release builds.
- `MYCHU_PRIVACY_BASE_URL`: Policy update root URL (HTTPS ending with `/`, defaults to `https://mychu-policy.rinn.moe/`).

## Local Run & Release Entrypoints

- **CLI Debug**: `pwsh -File scripts/run_debug.ps1 -Device <device-id>` (loads `.local/upgradelink.json` and optional `.local/supabase.json`).
- **CLI Release**: `pwsh -File scripts/build_android_release.ps1 -Channel official` (set `MAPBOX_DOWNLOADS_TOKEN` and `MAPBOX_PUBLIC_ACCESS_TOKEN`).
- **VS Code**: Use **MyCHU Debug (UL + Supabase)** or **MyCHU Debug (UL only)** in `.vscode/launch.json`.
- **Android Studio**: Use **MyCHU Debug** in `.run/MyCHU Debug.run.xml`.
- **GitHub Actions**: `.github/workflows/android-release.yml` reads environment secret `MYCHU_UPGRADELINK_CONFIG_JSON`, signing secrets, Mapbox tokens, and optional `MYCHU_SUPABASE_*` / `MYCHU_PRIVACY_BASE_URL` variables on the `android-release` environment.
