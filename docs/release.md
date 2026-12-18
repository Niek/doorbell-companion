# Releasing Doorbell Companion

Run [the release script](../tool/release.mjs) from the repository root on macOS with Node.js 22 or later. It has no npm dependencies. Routine releases target Google Play Internal and Open testing (`beta`), a public APK on GitHub Releases and TestFlight Internal and Private Beta. The script leaves store production tracks, listings, tester lists and public invitation settings alone.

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
- **GitHub Releases** — After store submissions, Android releases use `gplay releases generated` to download [Google Play’s signed universal APK](https://support.google.com/googleplay/android-developer/answer/9842756). The script stages it and the public release notes in a draft, then pushes a lightweight `vX.Y.Z` tag on the version commit. The [tag workflow](../.github/workflows/release.yml) checks the draft, Play certificate, package, version and build before publishing. The APK can go live while store review is pending. An iOS-only release skips this step.

## When Play tracks differ

An iOS-only release advances the shared version. The next Android release checks Internal against Play’s highest uploaded code and matches the release names and codes on both tracks to this repository’s version history. It can skip numbers used only on iOS. A draft, an unexpected build or a change to the planned track codes stops the release.

If an older Open testing build is in review, the script leaves that review in place. Internal and the other requested destinations can proceed. The report still marks Open testing incomplete. After publication, preview `--resume --android --dry-run` for the same version and confirm the promotion plan before resuming. Unverified review states block promotion. Never cancel a review to advance a track.

## iOS export compliance

The preview shows the iOS declaration state. Before bumping a version or publishing to either store, a release that includes iOS requires one active, approved French declaration for this app and a valid compliance code. If Apple is still reviewing it, rerun the preview after approval. Android-only releases skip this check.

The script reads the code from App Store Connect on each run, supplies it to Xcode through a temporary build configuration and checks the signed app’s Info.plist before upload. It checks the build’s declaration before TestFlight distribution and links the approved declaration if missing. A conflicting declaration or a build marked exempt stops distribution. Review the declaration again if the app’s cryptography changes.

## Check or resume

```sh
node tool/release.mjs --status
node tool/release.mjs --resume --dry-run
node tool/release.mjs --resume --notes "Original release notes"
```

After an interruption, check the exact version and build before retrying. A new `--patch` creates another version. Resume skips completed steps and waits for existing Apple uploads. Existing TestFlight notes are preserved. A fresh upload requires the original version commit at the tip of `main`. If a push failed, inspect the local commit and remote before pushing that commit. If an upload timed out, confirm the store has finished recording it before retrying. Investigate failed Apple uploads, unexpected Play releases or a consumed code in the relevant console.

The report separates hosted CI for the version commit from store states. A nonzero exit can mean that verification is incomplete. Play’s `completed` rollout can still be waiting for review. If the lifecycle response is empty, quota-limited or inconclusive, open Doorbell Companion in Play Console and check the Internal track or Publishing overview. Avoid repeated queries. Check Play Open testing availability separately before announcing it. TestFlight uses the existing Private Beta group.

Check [GitHub Releases](https://github.com/Niek/doorbell-companion/releases) and the tag workflow separately. Verify the exact tag and download `Doorbell-Companion.apk`. The [latest APK link](https://github.com/Niek/doorbell-companion/releases/latest/download/Doorbell-Companion.apk) works after the first publication.

If Play has not generated the universal APK yet, wait and resume. The script reuses a matching draft and pushes a missing tag on the original version commit. A tag alone cannot supply the APK. For a failed tag workflow, fix the cause and rerun the original job. If the workflow itself needed a fix, the rerun still uses the tagged workflow. Run **GitHub Release** from `main` with the original tag as input to verify and publish the existing draft. Never move a release tag.

## Set up the release Mac

- Install Git, GitHub CLI, Xcode, CocoaPods, the Android SDK and `gplay` (tested with 2.9.0). Configure Git push access, GitHub CLI with release write access and the Play publisher profile named in the script. GitHub Actions uses only its built-in token. Store signing credentials outside Git. Keep private key files readable only by the owner.
- Restore `app/android/key.properties` and `app/android/upload-keystore.jks`. Confirm the SHA-256 pin against the **upload key** in Play Console before updating it after a key rotation. The tag workflow separately pins the **app signing certificate** that Play uses for installed APKs. Review that pin if Play rotates its signing key.
- Use automatic signing for the Doorbell Companion App ID with Push Notifications enabled. Place the team App Manager key in `~/.config/doorbell-companion/testflight/AuthKey_<key ID>.p8` with `ASC_KEY_ID` and `ASC_ISSUER_ID` in the adjacent `config` file. Revisit the encryption declaration if the app’s use of encryption changes.
- Run `node tool/release.mjs --prepare-tools` to warm the cache. Releases also do this automatically before building. Flutter and Java versions come from [Android CI](../.github/workflows/android-apk.yml). The script reuses matching installations or caches the Flutter tag and checksum-verified Temurin JDK under `~/Library/Caches/companion-release`. Flutter uses isolated settings for release builds. Resolve any incompatible legacy `~/.flutter_settings` manually.

Use `node tool/release.mjs --verify-artifacts` to check existing local artifacts against the current version without uploading. Run `node --test tool/release.test.mjs` to exercise release logic offline.

## Sharing the tooling

The [modules](../tool/release/) copied from Dashboard Companion take the app identity and store settings from the caller. Toolchain selection, signed artifact checks, Play planning and TestFlight operations can be shared with another app. Keep repository checks, signing files, export options, build flags, group names and acceptance criteria in each app’s entry point. This checkout has no dependency on another repository.
