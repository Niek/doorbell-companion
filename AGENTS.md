# Doorbell Companion

Doorbell Companion handles incoming doorbell calls from Home Assistant on Android and iOS, including doorbells connected through UniFi Protect. Setup and device requirements are in the [project README](README.md).

## Repository layout

- [`app/lib/`](app/lib/) contains the shared Flutter UI.
- [`app/android/`](app/android/) contains the native Kotlin implementation for FCM, full-screen calls, and camera playback.
- [`app/ios/Runner/`](app/ios/Runner/) contains the native Swift implementation for PushKit, CallKit, and camera playback.
- [`worker/`](worker/) contains the stateless Cloudflare push relay. It serves `/push` for Android FCM, `/push/ios` for iOS VoIP pushes, and `/android` and `/ios` for Home Assistant sign-in.

The Android application ID and iOS bundle ID are both `nl.niek.doorbellcompanion`.

## Localisation

Keep app-owned messages in [app_en.arb](app/lib/l10n/app_en.arb), including native calls, notifications and iOS permission prompts. Run `node tool/translate.mjs` from the root after edits and commit the updated ARBs, lockfile and native resources. See [translations](docs/translations.md) for key naming, Gemini setup and manual corrections.

## Local checks

- From the root, run `node --test tool/translate.test.mjs` and `node tool/translate.mjs --check` offline.
- From `app/`, run `flutter pub get` and `flutter analyze`. Match the Flutter version in the Android workflow when reproducing CI.
- From `app/`, run `flutter build apk --release` for Android or `flutter build ios --simulator` on macOS for an iOS compile check. Use a signed iPhone build to verify APNs VoIP delivery and CallKit.
- In the app, use **View live** on a doorbell for camera and audio, then **Test ring** with the phone locked to verify the Home Assistant push path.
- From `worker/`, run `node --test index.test.mjs` and `npx wrangler deploy --dry-run` to test and check the relay bundle locally.
- From the repository root, run `node --test tool/release.test.mjs` to test the release tooling offline.

### Android UI checks on this Mac

Check `adb devices -l` first. Prefer the POCO when attached. If it's absent, use APKSim for quick Flutter UI checks before starting an Android emulator. An already-running emulator is just as fast for relaunching the installed app.

From `app/`, build the release APK and copy it outside `Documents` so APKSim can read it.

```sh
flutter build apk --release --target-platform android-arm64
sim_dir=$(mktemp -d /private/tmp/doorbell.XXXXXX)
cp build/app/outputs/flutter-apk/app-release.apk "$sim_dir/app.apk"
apksim --headless --adb auto --fresh --device 400x840@2 "$sim_dir/app.apk"
```

In another terminal, run the printed `adb connect localhost:PORT` command and target `adb -s localhost:PORT` for screenshots and input. Verify the rendered Flutter screen. Stop APKSim and remove the temporary copy when done.

Use the Android emulator or a phone for system UI, permissions and sign-in. Verify camera playback, audio, push delivery and locked-screen calls on a physical phone.

### Test with the Home Assistant demo

Use the isolated Fly Home Assistant instance for sign-in, camera playback, and push checks. The Git-ignored `.env` at the repository root contains `REVIEW_HA_URL`, `REVIEW_HA_USERNAME`, and `REVIEW_HA_PASSWORD`. Use these values for the app's Home Assistant sign-in and keep the password out of logs, screenshots, and shared notes. The password is also stored in macOS Keychain under service `doorbell-companion-review` and account `doorbell-reviewer`.

1. On a test device, connect to `REVIEW_HA_URL` and sign in with the demo credentials. If the first connection times out, allow up to a minute for Fly to start and retry.
2. Open **View live** on **Demo Doorbell** and check that the snapshot loads and the silent video loop plays.
3. On a physical phone, allow notifications, tap **Test ring**, and lock the phone during the three-second countdown. Confirm that the incoming call appears on the locked screen. Use a signed iPhone build for the APNs VoIP and CallKit check.

## GitHub Actions

Path filters apply to branch pushes and pull requests. The Android APK and Worker workflows also support manual `workflow_dispatch`.

- [Android APK](.github/workflows/android-apk.yml) runs analysis and tests and uploads a debug-signed CI artifact. Never distribute this APK to users.
- [GitHub Release](.github/workflows/release.yml) runs on new `vX.Y.Z` tags. It verifies the staged APK's Play signing certificate, package, version and build before publishing the draft.
- [Deploy Worker](.github/workflows/worker-deploy.yml) runs the Worker unit tests and a Wrangler `--dry-run` check on PRs and pushes when `worker/**` changes, and deploys the production `doorbell-companion` Worker on pushes to `main`. The workflow uses the Worker-scoped GitHub Actions secret `CLOUDFLARE_WORKER_DEPLOY_TOKEN`. Firebase and APNs credentials are runtime secrets in Cloudflare. [Relay setup](worker/README.md)

## Release a new version

When asked to **release a new version**, publish to **Internal testing** and **Open testing** (`beta`) on Google Play, publish the Android APK on **GitHub Releases**, and distribute to **Internal** and **Private Beta** on TestFlight. Follow both platforms unless the request specifies a narrower scope. An iOS-only release skips tagging and GitHub publication.

The Mac is usually locked, so verify releases through the store and GitHub APIs. Only check native TestFlight or install on a device when specifically requested and the device is accessible.

1. **Update the checkout.** Run `git switch main && git pull --ff-only origin main`. If there are unrelated changes, fetch `origin/main` and use a clean, detached worktree at that exact commit. For Android, copy the Git-ignored `app/android/key.properties` and `app/android/upload-keystore.jks` into it.
2. **Preview the release.** Read the [release guide](docs/release.md), unset custom relay URLs in the environment and Gradle properties, then run `node tool/release.mjs --dry-run` from the root on macOS with Node.js 22+. Review the changes, planned version and build, and the iOS export compliance status. The script retrieves the approved code from Apple automatically. Use `--android` or `--ios` throughout for single-platform delivery. New patches still check both stores for a shared build number.
3. **Publish an authorised patch.** Run `node tool/release.mjs --patch --notes "…"` with concise English (UK) notes of at most 500 characters. The script bumps the version, runs Flutter analysis and tests plus the C motion tests, pushes the version commit, then signs and publishes. After the requested store submissions, Android releases stage the Play-signed universal APK and public notes in a GitHub draft, then push `vX.Y.Z` on the version commit. This publishes the APK even if store review is still pending. Never move or force-push a release tag. Stop before replacing unexpected builds or cancelling a pending review.
4. **Recover an interrupted release.** Check `node tool/release.mjs --status` and `node tool/release.mjs --resume --dry-run`. Confirm the exact build and any pending uploads before running `node tool/release.mjs --resume --notes "Original release notes"`. Never start another patch for a partial release. A fresh upload requires the original version commit at the tip of `main`. Do not run the [manual script](app/release.mjs) alongside this workflow.
5. **Verify each requested destination.** Report the exact version, build and actual store state. Report hosted CI for the version commit separately. A nonzero exit can mean verification is incomplete even after a successful upload.
   - **GitHub Releases** requires the tag on the version commit, a successful tag workflow and a published release with a downloadable `Doorbell-Companion.apk`. Include its download link. If the tag exists but publishing failed, fix the cause and rerun the failed job on the original tag run.
   - **Google Play** requires a `completed` rollout for the exact code on both tracks. Check the script’s `lifecycle` field for each. Internal must be published. Open testing may be in review or published. If results are missing or quota-limited, check the Internal track or **Publishing overview** in Play Console instead of polling. Use **Send for review** if Open testing still needs submission unless quick checks indicate automatic submission. Confirm availability before announcing it. [Google Play publishing guide](https://support.google.com/googleplay/android-developer/answer/9859654)
   - **TestFlight** requires a `VALID` build in both groups, matching encryption, en-GB test notes and automatic notifications. Confirm **Internal** is `IN_BETA_TESTING` and report whether **Private Beta** is awaiting review, in review, approved or available to testers.

For a requested Android install check, use the [Internal test invite](https://play.google.com/apps/internaltest/4700516454089035458) with an account in the **Niek** tester group.

### Store credentials (new Mac setup)

- **Google Play:** Install `gplay` 2.9.0+ (`brew install PollyGlot/tap/gplay`) and register the service account in macOS Keychain with `gplay auth login --name doorbell-play-publisher --service-account /path/to/key.json`. Keep the Git-ignored Play upload key at `app/android/key.properties` and `app/android/upload-keystore.jks`. [gplay auth](https://gplay.sh/docs/concepts/authentication/) · [Flutter signing](https://docs.flutter.dev/deployment/android#sign-the-app)
- **App Store Connect / TestFlight:** Use an **App Manager** team API key for **Nivadema B.V.** (`N577R5DT64`) created in **Users and Access → Integrations → App Store Connect API → Team Keys**. Save `ASC_KEY_ID` and `ASC_ISSUER_ID` in `~/.config/doorbell-companion/testflight/config` and `AuthKey_<key ID>.p8` beside it with `chmod 600`. Doorbell Companion's explicit App ID has Push Notifications enabled and exports via [`app/ios/TestFlightExportOptions.plist`](app/ios/TestFlightExportOptions.plist). [Apple API keys](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/)
