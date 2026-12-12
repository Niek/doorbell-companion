# Releasing Doorbell Companion

Run [the release script](../tool/release.mjs) from the repository root on macOS with Node.js 22 or later. It has no npm dependencies. Routine releases target Google Play Internal and Open testing (`beta`) and TestFlight Internal and Private Beta. The script leaves production, store listings, tester lists and public invitation settings alone.

The existing [app/release.mjs](../app/release.mjs) remains available for manual version bumps, `--check`, `--skip-build`, `--no-wait` and `--retry-ios-upload`. Use one release path at a time. Never start a second patch for a partially published build.

## Plan a release

```sh
git switch main
git pull --ff-only origin main
node tool/release.mjs --dry-run
```

The preview reads the stores and shows commit subjects since the last version change. It does not fetch Git changes, install SDKs, run Flutter, push or publish. Unset any custom relay URL in the environment or Gradle properties. Check the planned build and write concise English (UK) release notes covering user-visible changes. Keep private details out of the notes.

```sh
node tool/release.mjs --patch --notes "Describe the changes here"
```

**This command commits, pushes and publishes.** Without `--notes` it prompts in a terminal. Add `--what-to-test "…"` for separate TestFlight instructions. Use `--android` or `--ios` to limit delivery. A new patch still reserves a common number by checking both stores. It uses the highest of the local build plus one, Play’s next unused code and one above Apple’s highest build or upload for the new version.

The script requires a clean checkout of the latest `main` or a detached worktree at the same commit. It changes `app/pubspec.yaml`, runs locked dependency resolution, analysis, Flutter tests and the C motion tracker tests, then pushes the version commit. It verifies the commit again before uploads. A fast-forward during preparation requires restarting so the running script matches the checkout.

- **Google Play** — Build a fresh AAB, check package, version, signature and pinned upload certificate, preview the upload and publish to Internal. Check the promotion plan before replacing Open testing. Unexpected releases and changes that would cancel a pending review stop the run.
- **TestFlight** — Archive with automatic signing, verify the signature, bundle, team and version, then upload with the [export options](../app/ios/TestFlightExportOptions.plist). Allow ten minutes for processing. The script uses the app’s current encryption declaration, fills missing en-GB What to Test, enables notifications, assigns Private Beta and submits for review when ready. Internal must contain the build and reach `IN_BETA_TESTING`.

## Check or resume

```sh
node tool/release.mjs --status
node tool/release.mjs --resume --dry-run
node tool/release.mjs --resume --notes "Original release notes"
```

After an interruption, check the exact version and build before retrying. A new `--patch` creates another version. Resume skips completed steps and waits for existing Apple uploads. Existing TestFlight notes are preserved. A fresh upload requires the original version commit at the tip of `main`. If a push failed, inspect the local commit and remote before pushing that commit. If an upload timed out, confirm the store has finished recording it before retrying. Investigate failed Apple uploads, unexpected Play releases or a consumed code in the relevant console.

The report separates hosted CI for the version commit from store states. A nonzero exit can mean that verification is incomplete. Play’s `completed` rollout can still be waiting for review. If the lifecycle response is empty, quota-limited or inconclusive, open Doorbell Companion in Play Console and check the Internal track or Publishing overview. Avoid repeated queries. Check Play Open testing availability separately before announcing it. TestFlight uses the existing Private Beta group.

## Set up the release Mac

- Install Git, GitHub CLI, Xcode, CocoaPods, the Android SDK and `gplay` (tested with 2.9.0). Configure Git push access, GitHub CLI and the Play publisher profile named in the script. Store signing credentials outside Git. Keep private key files readable only by the owner.
- Restore `app/android/key.properties` and `app/android/upload-keystore.jks`. Confirm the SHA-256 pin against the **upload key** in Play Console before updating it after a key rotation. CI’s debug-signed APKs cannot be used for Play.
- Use automatic signing for the Doorbell Companion App ID with Push Notifications enabled. Place the team App Manager key in `~/.config/doorbell-companion/testflight/AuthKey_<key ID>.p8` with `ASC_KEY_ID` and `ASC_ISSUER_ID` in the adjacent `config` file. Revisit the encryption declaration if the app’s use of encryption changes.
- Run `node tool/release.mjs --prepare-tools` to warm the cache. Releases also do this automatically before building. Flutter and Java versions come from [Android CI](../.github/workflows/android-apk.yml). The script reuses matching installations or caches the Flutter tag and checksum-verified Temurin JDK under `~/Library/Caches/companion-release`. Flutter uses isolated settings for release builds. Resolve any incompatible legacy `~/.flutter_settings` manually.

Use `node tool/release.mjs --verify-artifacts` to check existing local artifacts against the current version without uploading. Run `node --test tool/release.test.mjs` to exercise release logic offline.

## Sharing the tooling

The [modules](../tool/release/) copied from Dashboard Companion take the app identity and store settings from the caller. Toolchain selection, signed artifact checks, Play planning and TestFlight operations can be shared with another app. Keep repository checks, signing files, export options, build flags, group names and acceptance criteria in each app’s entry point. This checkout has no dependency on another repository.
