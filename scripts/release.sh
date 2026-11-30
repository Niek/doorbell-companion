#!/usr/bin/env bash
set -euo pipefail

# Build, upload, distribute, and verify Doorbell Companion releases on Google Play and TestFlight.
#
# Usage:
#   scripts/release.sh --check
#   scripts/release.sh [options] "<release notes>"
#
# Options:
#   --android           Publish Android only (Internal + Open testing)
#   --ios               Publish iOS only (TestFlight Internal + Private Beta)
#   --check             Run preflight checks and print current store versions without building or uploading
#   --skip-build        Reuse existing built artifacts (app-release.aab / DoorbellCompanion.xcarchive)
#   --no-wait           Upload iOS build without waiting for App Store Connect processing/distribution
#   --retry-ios-upload  Re-archive and re-upload iOS when the previous build upload failed
#   --allow-dirty       Allow running with uncommitted git changes
#   -h, --help          Show this help
#
# Environment overrides:
#   FLUTTER_BIN            Path to the flutter binary (defaults to "flutter" on PATH)
#   TESTFLIGHT_CONFIG_DIR  Path to App Store Connect API config (defaults to ~/.config/doorbell-companion/testflight)
#   TESTFLIGHT_WAIT_SECS   Seconds to wait for Apple build processing (defaults to 600)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$REPO_ROOT/app"
PACKAGE_NAME="nl.niek.doorbellcompanion"
GPLAY_ACCOUNT="doorbell-play-publisher"
DEVELOPMENT_TEAM="N577R5DT64"
TESTFLIGHT_CONFIG_DIR="${TESTFLIGHT_CONFIG_DIR:-$HOME/.config/doorbell-companion/testflight}"
TESTFLIGHT_WAIT_SECS="${TESTFLIGHT_WAIT_SECS:-600}"
FLUTTER_BIN="${FLUTTER_BIN:-flutter}"

DO_ANDROID=true
DO_IOS=true
CHECK_ONLY=false
SKIP_BUILD=false
NO_WAIT=false
RETRY_IOS_UPLOAD=false
ALLOW_DIRTY=false
RELEASE_NOTES=""

usage() {
  sed -n '4,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --android) DO_ANDROID=true; DO_IOS=false; shift ;;
    --ios) DO_ANDROID=false; DO_IOS=true; shift ;;
    --check) CHECK_ONLY=true; shift ;;
    --skip-build) SKIP_BUILD=true; shift ;;
    --no-wait) NO_WAIT=true; shift ;;
    --retry-ios-upload) RETRY_IOS_UPLOAD=true; shift ;;
    --allow-dirty) ALLOW_DIRTY=true; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; RELEASE_NOTES="${1:-}"; break ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -n "$RELEASE_NOTES" ]]; then
        echo "Unexpected extra argument: $1" >&2
        exit 2
      fi
      RELEASE_NOTES="$1"
      shift
      ;;
  esac
done

VERSION_LINE="$(awk '/^version:[[:space:]]*/ {print $2; exit}' "$APP_DIR/pubspec.yaml")"
if [[ -z "$VERSION_LINE" || "$VERSION_LINE" != *+* ]]; then
  echo "Could not parse version: X.Y.Z+N from $APP_DIR/pubspec.yaml" >&2
  exit 1
fi
VERSION_NAME="${VERSION_LINE%+*}"
BUILD_NUMBER="${VERSION_LINE#*+}"

CI_FLUTTER_VERSION="$(awk -F"'" '/flutter-version:/ {print $2; exit}' "$REPO_ROOT/.github/workflows/android-apk.yml" || true)"

check_flutter() {
  if ! command -v "$FLUTTER_BIN" >/dev/null 2>&1; then
    echo "Flutter binary not found: $FLUTTER_BIN (set FLUTTER_BIN if not on PATH)" >&2
    exit 1
  fi
  local actual
  actual="$("$FLUTTER_BIN" --version 2>/dev/null | awk 'NR==1 {print $2}')"
  echo "Flutter: $actual ($FLUTTER_BIN)${CI_FLUTTER_VERSION:+ [CI expects $CI_FLUTTER_VERSION]}"
  if [[ -n "$CI_FLUTTER_VERSION" && -n "$actual" && "$actual" != "$CI_FLUTTER_VERSION" ]]; then
    echo "Warning: Flutter $actual differs from CI version $CI_FLUTTER_VERSION (override with FLUTTER_BIN=/path/to/flutter)." >&2
  fi
}

check_android_prereqs() {
  command -v gplay >/dev/null 2>&1 || { echo "Missing gplay (brew install PollyGlot/tap/gplay)" >&2; exit 1; }
  command -v node >/dev/null 2>&1 || { echo "Missing node" >&2; exit 1; }
  command -v unzip >/dev/null 2>&1 || { echo "Missing unzip (required to validate Android App Bundle)" >&2; exit 1; }
  local auth_out
  auth_out="$(gplay auth status --account "$GPLAY_ACCOUNT")"
  echo "$auth_out"
  if ! grep -q "keyring" <<<"$auth_out"; then
    echo "Warning: gplay account $GPLAY_ACCOUNT is not using keyring backend." >&2
  fi
  if [[ "$CHECK_ONLY" == false ]]; then
    [[ -f "$APP_DIR/android/key.properties" ]] || { echo "Missing $APP_DIR/android/key.properties" >&2; exit 1; }
    [[ -f "$APP_DIR/android/upload-keystore.jks" ]] || { echo "Missing $APP_DIR/android/upload-keystore.jks" >&2; exit 1; }
  fi
}

check_ios_prereqs() {
  command -v node >/dev/null 2>&1 || { echo "Missing node (required for scripts/testflight.mjs)" >&2; exit 1; }
  command -v xcodebuild >/dev/null 2>&1 || { echo "Missing xcodebuild (Xcode is required for iOS releases)" >&2; exit 1; }
  [[ -x /usr/libexec/PlistBuddy ]] || { echo "Missing /usr/libexec/PlistBuddy" >&2; exit 1; }
  [[ -f "$TESTFLIGHT_CONFIG_DIR/config" ]] || { echo "Missing $TESTFLIGHT_CONFIG_DIR/config" >&2; exit 1; }
  # shellcheck disable=SC1091
  . "$TESTFLIGHT_CONFIG_DIR/config"
  [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]] || { echo "ASC_KEY_ID and ASC_ISSUER_ID must be set in $TESTFLIGHT_CONFIG_DIR/config" >&2; exit 1; }
  [[ -f "$TESTFLIGHT_CONFIG_DIR/AuthKey_${ASC_KEY_ID}.p8" ]] || { echo "Missing $TESTFLIGHT_CONFIG_DIR/AuthKey_${ASC_KEY_ID}.p8" >&2; exit 1; }
}

play_track_has_version() {
  local track="$1"
  local code="$2"
  local json="$3"
  node -e '
    const [track, code] = process.argv.slice(1);
    const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    const entry = (data.tracks || []).find((x) => x.track === track);
    const ok = (entry?.releases || []).some(
      (r) => r.status === "completed" && (r.versionCodes || []).map(String).includes(code)
    );
    process.exit(ok ? 0 : 1);
  ' "$track" "$code" <<<"$json"
}

validate_android_aab() {
  local aab_path="$1"
  [[ -f "$aab_path" ]] || { echo "Missing $aab_path" >&2; exit 1; }
  unzip -p "$aab_path" base/manifest/AndroidManifest.xml | node -e '
    const [expectedPkg, expectedName, expectedCode, aabPath] = process.argv.slice(1);
    const buf = require("node:fs").readFileSync(0);
    if (buf.length === 0) {
      console.error(`Failed to read base/manifest/AndroidManifest.xml from ${aabPath}`);
      process.exit(1);
    }
    function readVarint(b, o) {
      let v = 0n, shift = 0n;
      while (o < b.length) {
        const byte = BigInt(b[o++]);
        v |= (byte & 0x7fn) << shift;
        if ((byte & 0x80n) === 0n) return [Number(v), o];
        shift += 7n;
      }
      throw new Error("truncated protobuf varint");
    }
    function parseFields(b) {
      const fields = [];
      let o = 0;
      while (o < b.length) {
        const [tag, o1] = readVarint(b, o);
        const num = tag >>> 3, wire = tag & 7;
        if (wire === 0) { const [val, o2] = readVarint(b, o1); fields.push([num, wire, val]); o = o2; }
        else if (wire === 2) { const [len, o2] = readVarint(b, o1); fields.push([num, wire, b.subarray(o2, o2 + len)]); o = o2 + len; }
        else if (wire === 5) { fields.push([num, wire, b.readUInt32LE(o1)]); o = o1 + 4; }
        else if (wire === 1) { fields.push([num, wire, b.readBigUInt64LE(o1)]); o = o1 + 8; }
        else throw new Error("unsupported protobuf wire type " + wire);
      }
      return fields;
    }
    const root = parseFields(buf).find(([n, w]) => n === 1 && w === 2)?.[2];
    const elemFields = root ? parseFields(root) : [];
    const elemName = elemFields.find(([n, w]) => n === 3 && w === 2)?.[2]?.toString("utf8");
    if (elemName !== "manifest") {
      console.error(`Unexpected AndroidManifest root element "${elemName}" in ${aabPath}`);
      process.exit(1);
    }
    const attrs = {};
    for (const [n, w, v] of elemFields) {
      if (n !== 4 || w !== 2) continue;
      const af = parseFields(v);
      const name = af.find(([fn, fw]) => fn === 2 && fw === 2)?.[2]?.toString("utf8");
      const rawVal = af.find(([fn, fw]) => fn === 3 && fw === 2)?.[2]?.toString("utf8");
      const compiled = af.find(([fn, fw]) => fn === 6 && fw === 2)?.[2];
      let compiledStr;
      let intVal;
      if (compiled) {
        const itemFields = parseFields(compiled);
        // aapt.pb.Item: str = 2 (String{value=1}), raw_str = 3 (RawString{value=1}), prim = 7 (Primitive)
        const strMsg = itemFields.find(([fn, fw]) => (fn === 2 || fn === 3) && fw === 2)?.[2];
        if (strMsg) {
          compiledStr = parseFields(strMsg).find(([fn, fw]) => fn === 1 && fw === 2)?.[2]?.toString("utf8");
        }
        const prim = itemFields.find(([fn, fw]) => fn === 7 && fw === 2)?.[2];
        if (prim) {
          // aapt.pb.Primitive: int_decimal_value = 6 (int32), int_hexadecimal_value = 7 (uint32)
          const pf = parseFields(prim);
          intVal = pf.find(([fn, fw]) => (fn === 6 || fn === 7) && fw === 0)?.[2];
        }
      }
      if (name) {
        if (intVal !== undefined) attrs[name] = String(intVal);
        else if (compiledStr) attrs[name] = compiledStr;
        else attrs[name] = rawVal ?? "";
      }
    }
    if (attrs.package !== expectedPkg || attrs.versionName !== expectedName || attrs.versionCode !== expectedCode) {
      console.error(
        `Android bundle mismatch in ${aabPath}: found ${attrs.package} ${attrs.versionName} (${attrs.versionCode}), expected ${expectedPkg} ${expectedName} (${expectedCode})`
      );
      process.exit(1);
    }
    console.log(`Verified Android bundle: ${attrs.package} ${attrs.versionName} (${attrs.versionCode})`);
  ' "$PACKAGE_NAME" "$VERSION_NAME" "$BUILD_NUMBER" "$aab_path"
}

validate_ios_archive() {
  local archive_path="$1"
  local plist="$archive_path/Info.plist"
  [[ -f "$plist" ]] || { echo "Missing $plist" >&2; exit 1; }
  local bundle_id short_ver bundle_ver
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleIdentifier' "$plist")"
  short_ver="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' "$plist")"
  bundle_ver="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$plist")"
  if [[ "$bundle_id" != "$PACKAGE_NAME" || "$short_ver" != "$VERSION_NAME" || "$bundle_ver" != "$BUILD_NUMBER" ]]; then
    echo "iOS archive mismatch in $archive_path: found $bundle_id $short_ver ($bundle_ver), expected $PACKAGE_NAME $VERSION_NAME ($BUILD_NUMBER)" >&2
    exit 1
  fi
  echo "Verified iOS archive: $bundle_id $short_ver ($bundle_ver)"
}

echo "Target release from app/pubspec.yaml: $VERSION_NAME ($BUILD_NUMBER)"

if [[ "$CHECK_ONLY" == true ]]; then
  check_flutter
  if [[ "$DO_ANDROID" == true ]]; then
    echo ""
    echo "=== Google Play ==="
    check_android_prereqs
    gplay tracks list --account "$GPLAY_ACCOUNT" --package "$PACKAGE_NAME" \
      --output table --columns track,release,status,versionCodes
  fi
  if [[ "$DO_IOS" == true ]]; then
    echo ""
    echo "=== App Store Connect / TestFlight ==="
    check_ios_prereqs
    TESTFLIGHT_CONFIG_DIR="$TESTFLIGHT_CONFIG_DIR" node "$REPO_ROOT/scripts/testflight.mjs" builds
  fi
  exit 0
fi

if [[ -z "$RELEASE_NOTES" ]]; then
  echo "Release notes are required. Example: scripts/release.sh \"Fix reconnect after backup restore.\"" >&2
  exit 2
fi

if [[ "$ALLOW_DIRTY" == false ]] && [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
  echo "Working tree has uncommitted changes. Commit/push first, run from a clean worktree, or pass --allow-dirty." >&2
  exit 1
fi

check_flutter
[[ "$DO_ANDROID" == true ]] && check_android_prereqs
[[ "$DO_IOS" == true ]] && check_ios_prereqs

if [[ "$SKIP_BUILD" == false ]]; then
  echo ""
  echo "=== Resolving Flutter dependencies ==="
  (cd "$APP_DIR" && "$FLUTTER_BIN" pub get)
fi

if [[ "$DO_ANDROID" == true ]]; then
  echo ""
  echo "=== Google Play: $VERSION_NAME ($BUILD_NUMBER) ==="
  TRACKS_BEFORE="$(gplay tracks list --account "$GPLAY_ACCOUNT" --package "$PACKAGE_NAME" --output json)"

  if play_track_has_version internal "$BUILD_NUMBER" "$TRACKS_BEFORE"; then
    echo "Internal testing already has version code $BUILD_NUMBER (completed); skipping build and upload."
  else
    if [[ "$SKIP_BUILD" == false ]]; then
      (cd "$APP_DIR" && "$FLUTTER_BIN" build appbundle --release --no-pub)
    fi
    AAB_PATH="$APP_DIR/build/app/outputs/bundle/release/app-release.aab"
    validate_android_aab "$AAB_PATH"
    gplay releases upload "$AAB_PATH" \
      --account "$GPLAY_ACCOUNT" --package "$PACKAGE_NAME" \
      --track internal --complete --release-notes "$RELEASE_NOTES"
  fi

  if play_track_has_version beta "$BUILD_NUMBER" "$TRACKS_BEFORE"; then
    echo "Open testing (beta) already has version code $BUILD_NUMBER (completed); skipping promote."
  else
    gplay releases promote --account "$GPLAY_ACCOUNT" \
      --package "$PACKAGE_NAME" --from internal --to beta \
      --version-code "$BUILD_NUMBER" --complete
  fi

  TRACKS_AFTER="$(gplay tracks list --account "$GPLAY_ACCOUNT" --package "$PACKAGE_NAME" --output json)"
  echo ""
  echo "Google Play tracks:"
  gplay tracks list --account "$GPLAY_ACCOUNT" --package "$PACKAGE_NAME" \
    --output table --columns track,release,status,versionCodes

  if ! play_track_has_version internal "$BUILD_NUMBER" "$TRACKS_AFTER"; then
    echo "Error: Google Play internal track does not show version code $BUILD_NUMBER as completed." >&2
    exit 1
  fi
  if ! play_track_has_version beta "$BUILD_NUMBER" "$TRACKS_AFTER"; then
    echo "Error: Google Play beta track does not show version code $BUILD_NUMBER as completed." >&2
    exit 1
  fi
  echo "Note: Check Play Console Publishing overview (or release lifecycle state) for Open testing version code $BUILD_NUMBER and click Send for review if Play is waiting for it."
fi

if [[ "$DO_IOS" == true ]]; then
  echo ""
  echo "=== TestFlight: $VERSION_NAME ($BUILD_NUMBER) ==="
  # shellcheck disable=SC1091
  . "$TESTFLIGHT_CONFIG_DIR/config"
  ASC_KEY_PATH="$TESTFLIGHT_CONFIG_DIR/AuthKey_${ASC_KEY_ID}.p8"

  IOS_STATUS_JSON="$(TESTFLIGHT_CONFIG_DIR="$TESTFLIGHT_CONFIG_DIR" \
    node "$REPO_ROOT/scripts/testflight.mjs" status "$VERSION_NAME" "$BUILD_NUMBER")"
  IOS_STATUS="$(node -e 'console.log(JSON.parse(require("node:fs").readFileSync(0, "utf8")).status || "")' <<<"$IOS_STATUS_JSON")"
  FAILED_UPLOAD_IDS=()
  while IFS= read -r upload_id; do
    [[ -n "$upload_id" ]] && FAILED_UPLOAD_IDS+=("$upload_id")
  done < <(node -e '
    const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    const ids = Array.isArray(data.failedUploadIds) && data.failedUploadIds.length > 0
      ? data.failedUploadIds
      : (data.upload?.id ? [data.upload.id] : []);
    for (const id of ids) console.log(id);
  ' <<<"$IOS_STATUS_JSON")

  NEED_IOS_UPLOAD=false
  DISTRIBUTE_EXTRA_ARGS=()
  case "$IOS_STATUS" in
    NOT_FOUND)
      NEED_IOS_UPLOAD=true
      ;;
    UPLOAD_FAILED)
      if [[ "$RETRY_IOS_UPLOAD" == true ]]; then
        echo "Previous TestFlight upload(s) failed (${FAILED_UPLOAD_IDS[*]+${FAILED_UPLOAD_IDS[*]}}); retrying archive and upload (--retry-ios-upload)."
        NEED_IOS_UPLOAD=true
        for upload_id in ${FAILED_UPLOAD_IDS[@]+"${FAILED_UPLOAD_IDS[@]}"}; do
          DISTRIBUTE_EXTRA_ARGS+=(--ignore-upload "$upload_id")
        done
      else
        echo "Previous TestFlight upload for $VERSION_NAME ($BUILD_NUMBER) failed:" >&2
        echo "$IOS_STATUS_JSON" >&2
        echo "Fix the underlying issue and re-run with --retry-ios-upload to retry the same build number." >&2
        exit 1
      fi
      ;;
    UPLOAD_PROCESSING|PROCESSING|VALID)
      echo "Build $VERSION_NAME ($BUILD_NUMBER) is already on App Store Connect ($IOS_STATUS); skipping archive and upload."
      ;;
    *)
      echo "App Store Connect reports an unrecoverable status ($IOS_STATUS) for $VERSION_NAME ($BUILD_NUMBER):" >&2
      echo "$IOS_STATUS_JSON" >&2
      exit 1
      ;;
  esac

  if [[ "$NEED_IOS_UPLOAD" == true ]]; then
    ARCHIVE_PATH="$APP_DIR/build/ios/archive/DoorbellCompanion.xcarchive"
    if [[ "$SKIP_BUILD" == false ]]; then
      (
        cd "$APP_DIR"
        "$FLUTTER_BIN" build ios --release --config-only --no-codesign --no-pub
        xcodebuild archive \
          -workspace ios/Runner.xcworkspace -scheme Runner \
          -configuration Release -destination 'generic/platform=iOS' \
          -archivePath "$ARCHIVE_PATH" \
          -allowProvisioningUpdates \
          -authenticationKeyPath "$ASC_KEY_PATH" \
          -authenticationKeyID "$ASC_KEY_ID" \
          -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
          DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CODE_SIGN_STYLE=Automatic
      )
    fi
    validate_ios_archive "$ARCHIVE_PATH"
    (
      cd "$APP_DIR"
      xcodebuild -exportArchive \
        -archivePath "$ARCHIVE_PATH" \
        -exportPath "$APP_DIR/build/ios/testflight" \
        -exportOptionsPlist ios/TestFlightExportOptions.plist \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$ASC_KEY_PATH" \
        -authenticationKeyID "$ASC_KEY_ID" \
        -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
  fi

  if [[ "$NO_WAIT" == true ]]; then
    echo "Skipping TestFlight distribution (--no-wait). Finish later with:"
    printf '  node scripts/testflight.mjs distribute %q %q %q --wait %q' \
      "$VERSION_NAME" "$BUILD_NUMBER" "$RELEASE_NOTES" "$TESTFLIGHT_WAIT_SECS"
    for arg in ${DISTRIBUTE_EXTRA_ARGS[@]+"${DISTRIBUTE_EXTRA_ARGS[@]}"}; do
      printf ' %q' "$arg"
    done
    printf '\n'
  else
    TESTFLIGHT_CONFIG_DIR="$TESTFLIGHT_CONFIG_DIR" \
      node "$REPO_ROOT/scripts/testflight.mjs" distribute \
      "$VERSION_NAME" "$BUILD_NUMBER" "$RELEASE_NOTES" --wait "$TESTFLIGHT_WAIT_SECS" \
      ${DISTRIBUTE_EXTRA_ARGS[@]+"${DISTRIBUTE_EXTRA_ARGS[@]}"}
  fi
fi
