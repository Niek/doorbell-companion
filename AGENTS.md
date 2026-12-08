# Doorbell Companion

Doorbell Companion handles incoming doorbell calls from Home Assistant on Android and iOS, including doorbells connected through UniFi Protect. Setup and device requirements are in the [project README](README.md).

## Repository layout

- [`app/lib/`](app/lib/) contains the shared Flutter UI.
- [`app/android/`](app/android/) contains the native Kotlin implementation for FCM, full-screen calls, and camera playback.
- [`app/ios/Runner/`](app/ios/Runner/) contains the native Swift implementation for PushKit, CallKit, and camera playback.
- [`worker/`](worker/) contains the stateless Cloudflare push relay. It serves `/push` for Android FCM, `/push/ios` for iOS VoIP pushes, and `/android` and `/ios` for Home Assistant sign-in.

The Android application ID and iOS bundle ID are both `nl.niek.doorbellcompanion`.

## Local checks

- From `app/`, run `flutter pub get` and `flutter analyze`. Match the Flutter version in the Android workflow when reproducing CI.
- From `app/`, run `flutter build apk --release` for Android or `flutter build ios --simulator` on macOS for an iOS compile check. Use a signed iPhone build to verify APNs VoIP delivery and CallKit.
- In the app, use **View** on a doorbell for camera and audio, then **Test ring** with the phone locked to verify the Home Assistant push path.
- From `worker/`, run `node --test index.test.mjs` and `npx wrangler deploy --dry-run` to test and check the relay bundle locally.

### Test with the Home Assistant demo

Use the isolated Fly Home Assistant instance for sign-in, camera playback, and push checks. The Git-ignored `.env` at the repository root contains `REVIEW_HA_URL`, `REVIEW_HA_USERNAME`, and `REVIEW_HA_PASSWORD`. Use these values for the app's Home Assistant sign-in and keep the password out of logs, screenshots, and shared notes. The password is also stored in macOS Keychain under service `doorbell-companion-review` and account `doorbell-reviewer`.

1. On a test device, connect to `REVIEW_HA_URL` and sign in with the demo credentials. If the first connection times out, allow up to a minute for Fly to start and retry.
2. Open **View** on **Demo Doorbell** and check that the snapshot loads and the silent video loop plays.
3. On a physical phone, allow notifications, tap **Test ring**, and lock the phone during the three-second countdown. Confirm that the incoming call appears on the locked screen. Use a signed iPhone build for the APNs VoIP and CallKit check.

## GitHub Actions

Workflows use path filters so pushes and pull requests only run jobs for the area they touch (both also support manual `workflow_dispatch`).

- [Android APK](.github/workflows/android-apk.yml) runs `flutter analyze`, builds a release-mode APK, and uploads `app-release.apk` as an artifact when `app/**` changes.
- [Deploy Worker](.github/workflows/worker-deploy.yml) runs the Worker unit tests and a Wrangler `--dry-run` check on PRs and pushes when `worker/**` changes, and deploys the production `doorbell-companion` Worker on pushes to `main`. The workflow uses the Worker-scoped GitHub Actions secret `CLOUDFLARE_WORKER_DEPLOY_TOKEN`. Firebase and APNs credentials are runtime secrets in Cloudflare. [Relay setup](worker/README.md)

## Release a new version

When asked to **release a new version**, publish to **Internal testing** and **Open testing** (`beta`) on Google Play, and distribute to **Internal** and **Private Beta** on TestFlight. Follow both platforms unless the request specifies a narrower scope.

The Mac is usually locked, so routine releases finish with store-side API verification. Only check native TestFlight or install on a device when specifically requested and the device is accessible.

1. **Switch to `main` and pull:** Always switch to `main` and pull the latest changes (`git checkout main && git pull`) before releasing — never release from a feature branch or stale checkout. If the local working tree has unrelated changes, fetch `origin/main` and release from a clean temporary `git worktree` off `origin/main` (copying the Git-ignored `app/android/key.properties` and `app/android/upload-keystore.jks` into it).
2. **Check current store versions:** Run `app/release.mjs --check` to verify prerequisites and list the latest Google Play version codes and TestFlight builds.
3. **Bump and push `main`:** Update `version: X.Y.Z+N` once in [`app/pubspec.yaml`](app/pubspec.yaml) with `N` higher than every Play version code and every iOS build number for `X.Y.Z`. Commit as `Bump Doorbell Companion to X.Y.Z (N)` and push to `main`, then build both apps from that clean `main` checkout.
4. **Build, upload, and distribute:** Run [`app/release.mjs`](app/release.mjs) from the repo root with concise release notes describing what changed since the previous release:

   ```sh
   app/release.mjs 'Describe what changed in this build.'
   ```

   - Use `--android` or `--ios` for a single platform, `--no-wait` to skip waiting for Apple processing, and `--retry-ios-upload` to re-upload after a failed TestFlight upload. Set `FLUTTER_BIN=/path/to/flutter` if `flutter` on `PATH` does not match `.github/workflows/android-apk.yml`.
   - The script is idempotent: if a track or TestFlight build already exists, it skips completed steps and finishes the remaining destinations.
5. **Verify and report:** Report the exact version and build number on every destination:
   - **Google Play:** confirm `internal` and `beta` both show the exact version code as `completed` in `gplay tracks list`. A `completed` track can still await submission in Play Console, so `app/release.mjs` also prints the Open testing review state (`releaseLifecycleState`); Internal testing is never reviewed. If it says the release was not sent for review, use **Send for review** in Play Console **Publishing overview** unless quick checks say Play will submit automatically. Play's release-listing quota is small, so `--check` doesn't read review state: if the release reports `quota exceeded`, run `gplay releases lifecycle list --track beta --account doorbell-play-publisher --package nl.niek.doorbellcompanion` later, or check **Publishing overview** yourself. Report the actual status (running quick checks, waiting to send for review, in review, ready to publish, or available to testers). For a requested device install check, use the [Internal test invite](https://play.google.com/apps/internaltest/4700516454089035458) with an account in the **Niek** tester group. [Google Play publishing guide](https://support.google.com/googleplay/android-developer/answer/9859654)
   - **TestFlight:** confirm **Internal** (`IN_BETA_TESTING`) and **Private Beta** (awaiting review or available to testers) from `app/release.mjs`, then finish the release task. Apple adds new builds to **Internal** shortly after processing, so the script keeps checking for at least three minutes before reporting it missing.

### Store credentials (new Mac setup)

- **Google Play:** Install `gplay` 2.7.0+ (`brew install PollyGlot/tap/gplay`) and register the service account in macOS Keychain with `gplay auth login --name doorbell-play-publisher --service-account /path/to/key.json`. Keep the Git-ignored Play upload key at `app/android/key.properties` and `app/android/upload-keystore.jks`. [gplay auth](https://gplay.sh/docs/concepts/authentication/) · [Flutter signing](https://docs.flutter.dev/deployment/android#sign-the-app)
- **App Store Connect / TestFlight:** Use an **App Manager** team API key for **Nivadema B.V.** (`N577R5DT64`) created in **Users and Access → Integrations → App Store Connect API → Team Keys**. Save `ASC_KEY_ID` and `ASC_ISSUER_ID` in `~/.config/doorbell-companion/testflight/config` and `AuthKey_<key ID>.p8` beside it with `chmod 600`. Doorbell Companion's explicit App ID has Push Notifications enabled and exports via [`app/ios/TestFlightExportOptions.plist`](app/ios/TestFlightExportOptions.plist). [Apple API keys](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/)
