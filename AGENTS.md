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
- From `worker/`, run `npx wrangler deploy --dry-run` to check the relay bundle locally.

### Test with the Home Assistant demo

Use the isolated Fly Home Assistant instance for sign-in, camera playback, and push checks. The Git-ignored `.env` at the repository root contains `REVIEW_HA_URL`, `REVIEW_HA_USERNAME`, and `REVIEW_HA_PASSWORD`. Use these values for the app's Home Assistant sign-in and keep the password out of logs, screenshots, and shared notes. The password is also stored in macOS Keychain under service `doorbell-companion-review` and account `doorbell-reviewer`.

1. On a test device, connect to `REVIEW_HA_URL` and sign in with the demo credentials. If the first connection times out, allow up to a minute for Fly to start and retry.
2. Open **View** on **Demo Doorbell** and check that the snapshot loads and the silent video loop plays.
3. On a physical phone, allow notifications, tap **Test ring**, and lock the phone during the three-second countdown. Confirm that the incoming call appears on the locked screen. Use a signed iPhone build for the APNs VoIP and CallKit check.

## GitHub Actions

Pushes to `main` trigger both workflows, including documentation-only pushes.

- [Android APK](.github/workflows/android-apk.yml) builds a release-mode APK and uploads `app-release.apk` as an artifact on the workflow run.
- [Deploy Worker](.github/workflows/worker-deploy.yml) runs Wrangler from `worker/` and deploys the production `doorbell-companion` Worker. The workflow uses the Worker-scoped GitHub Actions secret `CLOUDFLARE_WORKER_DEPLOY_TOKEN`. Firebase and APNs credentials are runtime secrets in Cloudflare. [Relay setup](worker/README.md)

## Release a new version

When asked to **release a new version**, publish to **Internal testing** and submit to **Open testing** on Google Play. On TestFlight, distribute the build to **Internal** and **Private Beta**. Follow both platform sections below unless the request specifies a different scope.

Set the version and build number once in [`app/pubspec.yaml`](app/pubspec.yaml) and build both apps from the same checkout. For a new release, choose a number after `+` higher than every version code already uploaded to Google Play and every build number already uploaded for the same iOS version.

The Mac is usually locked. Verify the exact version and build number on each track and group using the stores' APIs or consoles. A routine release can finish with store-side verification. Check native TestFlight or install on a device only when specifically requested and the necessary device is accessible.

If a track or group already has the intended build, continue with the remaining destinations. Report each store's status, including uploads still processing and submissions awaiting review. Once submitted, report any pending review and finish the release task.

### Publish an Android test build

Install `gplay` with `brew install PollyGlot/tap/gplay`. The `doorbell-play-publisher` profile uses a key stored in macOS Keychain and has testing release access for Doorbell Companion. Run `gplay auth status --account doorbell-play-publisher` to check that the backend is `keyring`. On a new Mac, register the key with `gplay auth login --name doorbell-play-publisher --service-account /path/to/key.json`. [gplay authentication](https://gplay.sh/docs/concepts/authentication/)

1. From `app/`, run `flutter build appbundle --release` with the existing Play upload key. Gradle reads `app/android/key.properties`, which points to the local `app/android/upload-keystore.jks`. Both files are Git-ignored. [Flutter signing setup](https://docs.flutter.dev/deployment/android#sign-the-app)
2. From the repo root, publish the signed bundle to Internal testing. Replace the example release notes with the changes in this build.

   ```sh
   gplay releases upload app/build/app/outputs/bundle/release/app-release.aab \
     --account doorbell-play-publisher --package nl.niek.doorbellcompanion \
     --track internal --complete --release-notes 'Describe what changed in this build.'
   ```

3. From the repo root, promote the same version code to Open testing (`beta`). This uses the bundle and release notes already on Internal testing.

   ```sh
   version_code=$(awk -F+ '/^version: / {print $2}' app/pubspec.yaml)
   gplay releases promote --account doorbell-play-publisher \
     --package nl.niek.doorbellcompanion --from internal --to beta \
     --version-code "$version_code" --complete
   ```

4. Read both tracks back from Google Play. Verify the version code on each track and confirm Internal testing is `completed`. Check **Publishing overview** in Play Console for the Open testing release. Use **Send for review** if Play is waiting for it. If quick checks say Play will submit automatically, leave the submission to Play. Report the current status from Publishing overview, such as running quick checks, in review, ready to publish, or available to testers. [Google Play publishing guide](https://support.google.com/googleplay/android-developer/answer/9859654)

   ```sh
   gplay tracks list --account doorbell-play-publisher \
     --package nl.niek.doorbellcompanion \
     --output table --columns track,release,status,versionCodes
   ```

   For a requested install check, use Google Play with an account in the **Niek** tester group and confirm the installed build. [Internal test invite](https://play.google.com/apps/internaltest/4700516454089035458)

### Publish an iOS TestFlight build

Use an **App Manager** App Store Connect team API key for **Nivadema B.V.** (`N577R5DT64`) for Xcode provisioning, upload, and TestFlight distribution. The local `~/.config/doorbell-companion/testflight/config` sets `ASC_KEY_ID` and `ASC_ISSUER_ID`. Keep `AuthKey_<key ID>.p8` in the same directory with owner-only permissions. Doorbell Companion's explicit App ID has Push Notifications enabled.

An Account Holder or Admin creates the key in **Users and Access → Integrations → App Store Connect API → Team Keys**. Apple fixes a team key's role when it is created. A replacement App Manager team key has that role across all apps in the team. Install and verify the replacement before revoking the old key. [Apple's API key setup](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/)

1. From `app/`, prepare the Flutter configuration and archive the release with Xcode.

   ```sh
   testflight_config_dir="$HOME/.config/doorbell-companion/testflight"
   . "$testflight_config_dir/config" &&
   flutter build ios --release --config-only --no-codesign &&
   xcodebuild archive -workspace ios/Runner.xcworkspace -scheme Runner \
     -configuration Release -destination 'generic/platform=iOS' \
     -archivePath build/ios/archive/DoorbellCompanion.xcarchive \
     -allowProvisioningUpdates \
     -authenticationKeyPath "$testflight_config_dir/AuthKey_${ASC_KEY_ID}.p8" \
     -authenticationKeyID "$ASC_KEY_ID" \
     -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
     DEVELOPMENT_TEAM=N577R5DT64 CODE_SIGN_STYLE=Automatic
   ```

2. From `app/`, upload the signed archive using [`app/ios/TestFlightExportOptions.plist`](app/ios/TestFlightExportOptions.plist). These options allow external TestFlight distribution and preserve the version and build number from `pubspec.yaml`. A successful `xcodebuild` upload confirms Apple received the build. Check App Store Connect for processing and distribution status.

   ```sh
   testflight_config_dir="$HOME/.config/doorbell-companion/testflight"
   . "$testflight_config_dir/config" &&
   xcodebuild -exportArchive \
     -archivePath build/ios/archive/DoorbellCompanion.xcarchive \
     -exportPath build/ios/testflight \
     -exportOptionsPlist ios/TestFlightExportOptions.plist \
     -allowProvisioningUpdates \
     -authenticationKeyPath "$testflight_config_dir/AuthKey_${ASC_KEY_ID}.p8" \
     -authenticationKeyID "$ASC_KEY_ID" \
     -authenticationKeyIssuerID "$ASC_ISSUER_ID"
   ```

3. Use the same team key to [sign an App Store Connect API token](https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests). Find `nl.niek.doorbellcompanion` in `GET /v1/apps` and use `GET /v1/builds` with `include=preReleaseVersion` to match both the iOS version and build number in `app/pubspec.yaml`. Wait for that build's `processingState` to be `VALID`.

4. Use `GET /v1/apps/{appId}/betaGroups` to find **Private Beta** and **Internal**. For the exact build, use the API to complete Private Beta distribution.

   - Read `GET /v1/builds/{buildId}/betaBuildLocalizations` and save **What to Test** as `whatsNew` in the app's primary locale. Create the entry with `POST /v1/betaBuildLocalizations` or update its ID with `PATCH /v1/betaBuildLocalizations/{localizationId}`.
   - Read `GET /v1/builds/{buildId}/buildBetaDetail` and set `autoNotifyEnabled` to `true` with `PATCH /v1/buildBetaDetails/{detailId}` if needed.
   - Read `GET /v1/betaGroups/{groupId}/builds`. If **Private Beta** lacks the build, add it with `POST /v1/betaGroups/{groupId}/relationships/builds` and the body `{"data":[{"type":"builds","id":"<buildId>"}]}`.
   - If the build still shows `READY_FOR_BETA_SUBMISSION`, check `GET /v1/builds/{buildId}/betaAppReviewSubmission`. Create the review with `POST /v1/betaAppReviewSubmissions` if it has no submission. Set `data.type` to `betaAppReviewSubmissions` and `data.relationships.build.data` to `{"type":"builds","id":"<buildId>"}`. [Apple's TestFlight API](https://developer.apple.com/documentation/appstoreconnectapi/prerelease-versions-and-beta-testers) · [Beta review submissions](https://developer.apple.com/documentation/appstoreconnectapi/beta-app-review-submissions)

5. Read back both groups' build lists and the exact build's beta detail. **Internal** automatically distributes eligible builds. Verify that the build is in **Internal** with `internalBuildState=IN_BETA_TESTING`, and that it is in **Private Beta** with review pending or available to testers. Report the external status and finish once it is submitted. [Apple's internal testing guide](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/)
