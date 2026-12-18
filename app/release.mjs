#!/usr/bin/env node
// Build, upload, distribute, and verify Doorbell Companion releases on Google Play and TestFlight.
//
// Usage:
//   app/release.mjs --check [--android|--ios]
//   app/release.mjs [options] "<release notes>"
//
// Options:
//   --android           Publish Android only (Internal + Open testing)
//   --ios               Publish iOS only (TestFlight Internal + Private Beta)
//   --check             Check prerequisites and list current store versions
//   --skip-build        Reuse existing built artifacts (app-release.aab / DoorbellCompanion.xcarchive)
//   --no-wait           Upload iOS build without waiting for processing/distribution
//   --retry-ios-upload  Re-archive and re-upload iOS after a failed App Store Connect upload
//   --allow-dirty       Allow running with uncommitted git changes
//   -h, --help          Show this help
//
// Env: FLUTTER_BIN, TESTFLIGHT_CONFIG_DIR, TESTFLIGHT_WAIT_SECS, ASC_API_BASE_URL

import { declarationFor, ensureDeclaration, requireApproval, verifyExportPlist, withExportConfig } from '../tool/release/encryption.mjs';
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const APP = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(APP, '..');
const PKG = 'nl.niek.doorbellcompanion';
const GPLAY_ACCOUNT = 'doorbell-play-publisher';
const TEAM_ID = 'N577R5DT64';
const FLUTTER = process.env.FLUTTER_BIN || 'flutter';
const TF_DIR = process.env.TESTFLIGHT_CONFIG_DIR || path.join(os.homedir(), '.config/doorbell-companion/testflight');
const WAIT_SECS = Number(process.env.TESTFLIGHT_WAIT_SECS ?? 600);
const INTERNAL_GRACE_SECS = 180;
const ASC_BASE = (process.env.ASC_API_BASE_URL || 'https://api.appstoreconnect.apple.com').replace(/\/+$/, '');
const OK_EXTERNAL = new Set(['WAITING_FOR_BETA_REVIEW', 'IN_BETA_REVIEW', 'BETA_APPROVED', 'IN_BETA_TESTING']);

const run = (cmd, args, opts = {}) =>
  execFileSync(cmd, args, { stdio: 'inherit', ...opts });
const capture = (cmd, args, opts = {}) =>
  execFileSync(cmd, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], ...opts });
const shQuote = (s) => `'${String(s).replaceAll("'", `'\\''`)}'`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const die = (msg, code = 1) => { console.error(msg); process.exit(code); };

function parsePubspec() {
  const m = fs.readFileSync(path.join(APP, 'pubspec.yaml'), 'utf8').match(/^version:\s*([^\s+]+)\+([^\s#]+)/m);
  if (!m) die(`Could not parse version: X.Y.Z+N from ${path.join(APP, 'pubspec.yaml')}`);
  return { version: m[1], build: m[2] };
}

function checkFlutter() {
  const ci = fs.readFileSync(path.join(REPO, '.github/workflows/android-apk.yml'), 'utf8')
    .match(/flutter-version:\s*'([^']+)'/)?.[1];
  const actual = capture(FLUTTER, ['--version']).split(/\r?\n/)[0]?.split(/\s+/)[1] || 'unknown';
  console.log(`Flutter: ${actual} (${FLUTTER})${ci ? ` [CI expects ${ci}]` : ''}`);
  if (ci && actual !== ci) console.error(`Warning: Flutter ${actual} differs from CI ${ci} (override via FLUTTER_BIN).`);
}

// --- Artifact version validators ---

export function readAabManifest(aabPath) {
  if (!fs.existsSync(aabPath)) throw new Error(`Missing ${aabPath}`);
  const buf = execFileSync('unzip', ['-p', aabPath, 'base/manifest/AndroidManifest.xml'], { maxBuffer: 16 * 1024 * 1024 });
  const readVarint = (b, o) => {
    let v = 0n, s = 0n;
    while (o < b.length) {
      const byte = BigInt(b[o++]);
      v |= (byte & 0x7fn) << s;
      if ((byte & 0x80n) === 0n) return [Number(v), o];
      s += 7n;
    }
    throw new Error('Truncated protobuf varint');
  };
  const fields = (b) => {
    const out = [];
    for (let o = 0; o < b.length;) {
      const [tag, o1] = readVarint(b, o);
      const n = tag >>> 3, w = tag & 7;
      if (w === 0) { const [v, o2] = readVarint(b, o1); out.push([n, w, v]); o = o2; }
      else if (w === 2) { const [l, o2] = readVarint(b, o1); out.push([n, w, b.subarray(o2, o2 + l)]); o = o2 + l; }
      else if (w === 5) { out.push([n, w, b.readUInt32LE(o1)]); o = o1 + 4; }
      else if (w === 1) { out.push([n, w, b.readBigUInt64LE(o1)]); o = o1 + 8; }
      else throw new Error(`Unsupported protobuf wire type ${w}`);
    }
    return out;
  };
  const root = fields(buf).find(([n, w]) => n === 1 && w === 2)?.[2];
  const elem = root ? fields(root) : [];
  if (elem.find(([n, w]) => n === 3 && w === 2)?.[2]?.toString('utf8') !== 'manifest') {
    throw new Error(`Invalid AndroidManifest.xml in ${aabPath}`);
  }
  const attrs = {};
  for (const [n, w, v] of elem) {
    if (n !== 4 || w !== 2) continue;
    const af = fields(v);
    const name = af.find(([fn, fw]) => fn === 2 && fw === 2)?.[2]?.toString('utf8');
    const raw = af.find(([fn, fw]) => fn === 3 && fw === 2)?.[2]?.toString('utf8');
    const compiled = af.find(([fn, fw]) => fn === 6 && fw === 2)?.[2];
    let intVal, strVal;
    if (compiled) {
      const cf = fields(compiled);
      const strMsg = cf.find(([fn, fw]) => (fn === 2 || fn === 3) && fw === 2)?.[2];
      if (strMsg) strVal = fields(strMsg).find(([fn, fw]) => fn === 1 && fw === 2)?.[2]?.toString('utf8');
      const prim = cf.find(([fn, fw]) => fn === 7 && fw === 2)?.[2];
      if (prim) intVal = fields(prim).find(([fn, fw]) => (fn === 6 || fn === 7) && fw === 0)?.[2];
    }
    if (name) attrs[name] = intVal !== undefined ? String(intVal) : (strVal || raw || '');
  }
  return { pkg: attrs.package, version: attrs.versionName, build: attrs.versionCode };
}

export function validateAndroidAab(aabPath, expected) {
  const got = readAabManifest(aabPath);
  if (got.pkg !== PKG || got.version !== expected.version || got.build !== expected.build) {
    throw new Error(`Android bundle mismatch in ${aabPath}: found ${got.pkg} ${got.version} (${got.build}), expected ${PKG} ${expected.version} (${expected.build})`);
  }
  console.log(`Verified Android bundle: ${got.pkg} ${got.version} (${got.build})`);
}

export function validateIosArchive(archivePath, expected) {
  const plist = path.join(archivePath, 'Info.plist');
  if (!fs.existsSync(plist)) throw new Error(`Missing ${plist}`);
  const get = (k) => capture('/usr/libexec/PlistBuddy', ['-c', `Print :ApplicationProperties:${k}`, plist]).trim();
  const got = { pkg: get('CFBundleIdentifier'), version: get('CFBundleShortVersionString'), build: get('CFBundleVersion') };
  if (got.pkg !== PKG || got.version !== expected.version || got.build !== expected.build) {
    throw new Error(`iOS archive mismatch in ${archivePath}: found ${got.pkg} ${got.version} (${got.build}), expected ${PKG} ${expected.version} (${expected.build})`);
  }
  console.log(`Verified iOS archive: ${got.pkg} ${got.version} (${got.build})`);
}

// --- Google Play ---

const gplayArgs = (args) => [...args, '--account', GPLAY_ACCOUNT, '--package', PKG];
const gplay = (args) => capture('gplay', gplayArgs(args));
const runGplay = (args) => run('gplay', gplayArgs(args));
const listTracks = () => JSON.parse(gplay(['tracks', 'list', '--output', 'json']));
const trackHasCompleted = (tracksJson, track, build) =>
  (tracksJson.tracks || []).find((t) => t.track === track)?.releases?.some(
    (r) => r.status === 'completed' && (r.versionCodes || []).map(String).includes(build),
  ) ?? false;

function printTracks(tracksJson) {
  const rows = [['TRACK', 'RELEASE', 'STATUS', 'VERSION_CODES']];
  for (const t of tracksJson.tracks || []) {
    const releases = t.releases?.length ? t.releases : [{}];
    for (const r of releases) rows.push([t.track, r.name ?? '', r.status ?? '', (r.versionCodes || []).join(',')]);
  }
  const widths = rows[0].map((_, i) => Math.max(...rows.map((row) => row[i].length)));
  for (const row of rows) console.log(row.map((cell, i) => cell.padEnd(widths[i])).join('  ').trimEnd());
}

const PLAY_STATES = {
  RELEASE_LIFECYCLE_STATE_PUBLISHED: 'available to testers',
  RELEASE_LIFECYCLE_STATE_IN_REVIEW: 'in review (sent for review; nothing to do)',
  RELEASE_LIFECYCLE_STATE_APPROVED_NOT_PUBLISHED: 'approved, not published: publish it in Play Console Publishing overview',
  RELEASE_LIFECYCLE_STATE_NOT_SENT_FOR_REVIEW:
    'not sent for review: unless Publishing overview says Play will send it after quick checks, click Send for review',
  RELEASE_LIFECYCLE_STATE_NOT_APPROVED: 'not approved: check Play Console Inbox and Policy status',
  RELEASE_LIFECYCLE_STATE_DRAFT: 'draft',
};

// Prints the review state of Open testing releases; Internal testing releases are never reviewed.
// Play's release-listing quota is small (a --check right before a release used it up), so only the
// release calls this, once, after promoting. Prints the reason and returns false if it could not check.
function printOpenTestingState(build) {
  let releases;
  try {
    releases = JSON.parse(gplay(['releases', 'lifecycle', 'list', '--track', 'beta', '--output', 'json'])).releases || [];
  } catch (err) {
    const reason = String(err.stderr || err.message).match(/^gplay: (.+)$/m)?.[1] ?? String(err.message).split('\n')[0];
    console.log(`Could not read the Open testing review state: ${reason}`);
    if (/quota exceeded/i.test(reason)) {
      console.log(`Play limits how often releases can be listed. Check again later with: gplay releases lifecycle list --track beta --account ${GPLAY_ACCOUNT} --package ${PKG}`);
    }
    return false;
  }
  const shown = releases.filter(
    (r) => r.releaseName === build || (r.activeArtifacts || []).some((a) => String(a.versionCode) === build),
  );
  console.log(`Open testing review state for versionCode ${build}:`);
  if (shown.length === 0) console.log(`  versionCode ${build} not found`);
  for (const r of shown) {
    const state = r.releaseLifecycleState;
    console.log(`  ${r.releaseName}: ${PLAY_STATES[state] ?? state ?? 'unknown'}`);
  }
  return true;
}

function releaseAndroid({ version, build }, opts) {
  console.log(`\n=== Google Play: ${version} (${build}) ===`);
  const tracksBefore = listTracks();
  if (trackHasCompleted(tracksBefore, 'internal', build)) {
    console.log(`Internal testing already has versionCode ${build} (completed); skipping build/upload.`);
  } else {
    if (!opts.skipBuild) run(FLUTTER, ['build', 'appbundle', '--release', '--no-pub'], { cwd: APP });
    const aab = path.join(APP, 'build/app/outputs/bundle/release/app-release.aab');
    validateAndroidAab(aab, { version, build });
    runGplay(['releases', 'upload', aab, '--track', 'internal', '--complete', '--release-notes', opts.notes]);
  }
  if (trackHasCompleted(tracksBefore, 'beta', build)) {
    console.log(`Open testing (beta) already has versionCode ${build} (completed); skipping promote.`);
  } else {
    runGplay(['releases', 'promote', '--from', 'internal', '--to', 'beta', '--version-code', build, '--complete']);
  }
  const tracksAfter = listTracks();
  printTracks(tracksAfter);
  for (const t of ['internal', 'beta']) {
    if (!trackHasCompleted(tracksAfter, t, build)) die(`Google Play ${t} track is missing completed versionCode ${build}`);
  }
  if (!printOpenTestingState(build)) {
    console.log(`Check Open testing versionCode ${build} in Play Console Publishing overview, and click Send for review if Play is waiting.`);
  }
}

// --- App Store Connect / TestFlight ---

function loadAscConfig() {
  const cfgPath = path.join(TF_DIR, 'config');
  if (!fs.existsSync(cfgPath)) die(`Missing ${cfgPath}`);
  const env = Object.fromEntries(
    fs.readFileSync(cfgPath, 'utf8').split(/\r?\n/)
      .map((l) => l.match(/^\s*(?:export\s+)?([A-Z0-9_]+)\s*=\s*["']?([^"'\s#]+)["']?/))
      .filter(Boolean).map((m) => [m[1], m[2]]),
  );
  if (!env.ASC_KEY_ID || !env.ASC_ISSUER_ID) die(`ASC_KEY_ID and ASC_ISSUER_ID must be set in ${cfgPath}`);
  const keyPath = path.join(TF_DIR, `AuthKey_${env.ASC_KEY_ID}.p8`);
  if (!fs.existsSync(keyPath)) die(`Missing ${keyPath}`);
  return { keyId: env.ASC_KEY_ID, issuerId: env.ASC_ISSUER_ID, keyPath, privateKey: fs.readFileSync(keyPath, 'utf8') };
}

export function createAscClient(cfg = loadAscConfig(), baseUrl = ASC_BASE) {
  const jwt = () => {
    const now = Math.floor(Date.now() / 1000);
    const unsigned = [
      { alg: 'ES256', kid: cfg.keyId, typ: 'JWT' },
      { iss: cfg.issuerId, iat: now, exp: now + 900, aud: 'appstoreconnect-v1' },
    ].map((x) => Buffer.from(JSON.stringify(x)).toString('base64url')).join('.');
    const sig = crypto.sign('sha256', Buffer.from(unsigned), { key: cfg.privateKey, dsaEncoding: 'ieee-p1363' });
    return `${unsigned}.${sig.toString('base64url')}`;
  };
  const req = async (method, p, body) => {
    const maxAttempts = method === 'GET' ? 3 : 1;
    let lastError;
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        const res = await fetch(p.startsWith('http') ? p : `${baseUrl}${p}`, {
          method,
          signal: AbortSignal.timeout(30_000),
          headers: { Authorization: `Bearer ${jwt()}`, 'Content-Type': 'application/json' },
          body: body !== undefined ? JSON.stringify(body) : undefined,
        });
        const text = await res.text();
        if (!res.ok) {
          const err = new Error(`ASC ${method} ${p} -> HTTP ${res.status}: ${text}`);
          if (attempt < maxAttempts && res.status >= 500) {
            lastError = err;
            await sleep(attempt * 1_500);
            continue;
          }
          throw err;
        }
        return text ? JSON.parse(text) : null;
      } catch (err) {
        if (attempt < maxAttempts && !String(err?.message).startsWith('ASC ')) {
          lastError = err;
          await sleep(attempt * 1_500);
          continue;
        }
        throw err;
      }
    }
    throw lastError;
  };
  const paginate = async (p) => {
    const items = [];
    for (let next = p; next;) {
      const res = await req('GET', next);
      items.push(...(res.data || []));
      next = res.links?.next || null;
    }
    return items;
  };
  const declaration = appId => declarationFor(appId, p => paginate('/v1/' + p));
  const request = (method, p, data) => req(method, '/v1/' + p, data && { data });
  const mapBuild = (b, inc) => {
    const prv = b.relationships?.preReleaseVersion?.data;
    const det = b.relationships?.buildBetaDetail?.data;
    const detail = det ? inc.get(`${det.type}:${det.id}`) : null;
    return {
      id: b.id,
      version: prv ? inc.get(`${prv.type}:${prv.id}`)?.attributes?.version ?? null : null,
      buildNumber: b.attributes?.version ?? null,
      encryption: b.attributes?.usesNonExemptEncryption,
      processingState: b.attributes?.processingState ?? null,
      uploadedDate: b.attributes?.uploadedDate ?? null,
      autoNotifyEnabled: detail?.attributes?.autoNotifyEnabled ?? null,
      internalBuildState: detail?.attributes?.internalBuildState ?? null,
      externalBuildState: detail?.attributes?.externalBuildState ?? null,
    };
  };
  const findApp = async () => {
    const app = (await req('GET', `/v1/apps?filter[bundleId]=${encodeURIComponent(PKG)}`)).data?.[0];
    if (!app) throw new Error(`App ${PKG} not found in App Store Connect`);
    return app;
  };
  const listBuilds = async (appId, query = 'sort=-uploadedDate&limit=10') => {
    const res = await req('GET', `/v1/builds?filter[app]=${appId}&include=preReleaseVersion,buildBetaDetail&${query}`);
    const inc = new Map((res.included || []).map((x) => [`${x.type}:${x.id}`, x]));
    return (res.data || []).map((b) => mapBuild(b, inc));
  };
  const findBuild = async (appId, version, build) => {
    const q = new URLSearchParams({ 'filter[preReleaseVersion.version]': version, 'filter[version]': build, limit: '5' });
    return (await listBuilds(appId, q.toString())).find((b) => b.version === version && b.buildNumber === build) ?? null;
  };
  const listUploads = async (appId, version, build) => {
    const q = new URLSearchParams({
      'filter[cfBundleShortVersionString]': version, 'filter[cfBundleVersion]': build, 'filter[platform]': 'IOS', limit: '200',
    });
    return (await paginate(`/v1/apps/${appId}/buildUploads?${q}`))
      .map((u) => ({
        id: u.id, version: u.attributes?.cfBundleShortVersionString, buildNumber: u.attributes?.cfBundleVersion,
        state: u.attributes?.state?.state ?? null, errors: u.attributes?.state?.errors ?? [],
        createdDate: u.attributes?.createdDate ?? null,
      }))
      .filter((u) => u.version === version && u.buildNumber === build)
      .sort((a, b) => String(b.createdDate || '').localeCompare(String(a.createdDate || '')));
  };
  const betaGroups = async (appId) => {
    const list = (await req('GET', `/v1/apps/${appId}/betaGroups?limit=50`)).data || [];
    return {
      internal: list.find((g) => g.attributes?.name === 'Internal') ?? null,
      privateBeta: list.find((g) => g.attributes?.name === 'Private Beta') ?? null,
    };
  };
  const groupHasBuild = async (groupId, buildId) =>
    (await paginate(`/v1/betaGroups/${groupId}/builds?limit=200`)).some((b) => b.id === buildId);

  const inspectTarget = async (appId, version, build, ignoreFailedIds = new Set()) => {
    const found = await findBuild(appId, version, build);
    if (found) return { status: found.processingState, build: found, failedUploadIds: [] };
    const allUploads = await listUploads(appId, version, build);
    const failedUploadIds = allUploads.filter((u) => u.state === 'FAILED').map((u) => u.id);
    const visible = allUploads.filter((u) => !(u.state === 'FAILED' && ignoreFailedIds.has(u.id)));
    const active = visible.find((u) => u.state !== 'FAILED') ?? visible[0] ?? null;
    if (!active) return { status: 'NOT_FOUND', upload: null, failedUploadIds };
    return { status: active.state === 'FAILED' ? 'UPLOAD_FAILED' : 'UPLOAD_PROCESSING', upload: active, failedUploadIds };
  };

  const distribute = async (app, version, buildNumber, notes, { waitSecs = 0, ignoreFailedIds = new Set() } = {}) => {
    const deadline = Date.now() + waitSecs * 1000;
    let state = await inspectTarget(app.id, version, buildNumber, ignoreFailedIds);
    while (Date.now() < deadline && (state.status === 'NOT_FOUND' || state.status === 'UPLOAD_PROCESSING' || state.status === 'PROCESSING')) {
      console.error(`Waiting for TestFlight ${version} (${buildNumber}): ${state.status}…`);
      await sleep(20_000);
      state = await inspectTarget(app.id, version, buildNumber, ignoreFailedIds);
    }
    if (state.status !== 'VALID') {
      return { ok: false, exitCode: state.status === 'NOT_FOUND' ? 2 : (state.status.includes('PROCESSING') ? 3 : 1), summary: { version, buildNumber, ...state } };
    }
    const b = state.build;
    await ensureDeclaration(request, b, await declaration(app.id));
    const locale = app.attributes?.primaryLocale || 'en-US';
    const locs = (await req('GET', `/v1/builds/${b.id}/betaBuildLocalizations`)).data || [];
    const primaryLoc = locs.find((l) => l.attributes?.locale === locale);
    if (primaryLoc) {
      if (primaryLoc.attributes?.whatsNew !== notes) {
        await req('PATCH', `/v1/betaBuildLocalizations/${primaryLoc.id}`, {
          data: { type: 'betaBuildLocalizations', id: primaryLoc.id, attributes: { whatsNew: notes } },
        });
      }
    } else {
      await req('POST', '/v1/betaBuildLocalizations', {
        data: { type: 'betaBuildLocalizations', attributes: { locale, whatsNew: notes }, relationships: { build: { data: { type: 'builds', id: b.id } } } },
      });
    }
    const detail = (await req('GET', `/v1/builds/${b.id}/buildBetaDetail`)).data;
    if (detail && detail.attributes?.autoNotifyEnabled !== true) {
      await req('PATCH', `/v1/buildBetaDetails/${detail.id}`, {
        data: { type: 'buildBetaDetails', id: detail.id, attributes: { autoNotifyEnabled: true } },
      });
    }
    const groups = await betaGroups(app.id);
    if (!groups.privateBeta) throw new Error('Private Beta group not found in App Store Connect');
    if (!(await groupHasBuild(groups.privateBeta.id, b.id))) {
      await req('POST', `/v1/betaGroups/${groups.privateBeta.id}/relationships/builds`, { data: [{ type: 'builds', id: b.id }] });
    }
    let reviewState = null;
    const refreshed = (await req('GET', `/v1/builds/${b.id}/buildBetaDetail`)).data;
    if (refreshed?.attributes?.externalBuildState === 'READY_FOR_BETA_SUBMISSION') {
      const existing = await req('GET', `/v1/builds/${b.id}/betaAppReviewSubmission`).catch(() => null);
      const sub = existing?.data?.id
        ? existing.data
        : (await req('POST', '/v1/betaAppReviewSubmissions', {
          data: { type: 'betaAppReviewSubmissions', relationships: { build: { data: { type: 'builds', id: b.id } } } },
        })).data;
      reviewState = sub?.attributes?.betaReviewState ?? null;
    }
    const verify = async () => {
      const finalDetail = (await req('GET', `/v1/builds/${b.id}/buildBetaDetail`)).data;
      const inInternalGroup = groups.internal ? await groupHasBuild(groups.internal.id, b.id) : false;
      const inPrivateBetaGroup = await groupHasBuild(groups.privateBeta.id, b.id);
      const { autoNotifyEnabled, internalBuildState, externalBuildState } = finalDetail?.attributes || {};
      const internalErrors = [];
      if (!inInternalGroup) internalErrors.push('Build is not in the Internal beta group');
      if (internalBuildState !== 'IN_BETA_TESTING') internalErrors.push(`Expected internalBuildState=IN_BETA_TESTING, got ${internalBuildState}`);
      const otherErrors = [];
      if (!inPrivateBetaGroup) otherErrors.push('Build is not in the Private Beta group');
      if (autoNotifyEnabled !== true) otherErrors.push(`Expected autoNotifyEnabled=true, got ${autoNotifyEnabled}`);
      if (!OK_EXTERNAL.has(externalBuildState)) otherErrors.push(`Unexpected externalBuildState=${externalBuildState}`);
      return {
        autoNotifyEnabled, internalBuildState, externalBuildState, inInternalGroup, inPrivateBetaGroup,
        errors: [...internalErrors, ...otherErrors],
        // Apple adds new builds to the Internal group itself (automatic distribution) shortly after
        // processing; until then the build is READY_FOR_BETA_TESTING and not yet in the group.
        waitingForInternal: internalErrors.length > 0 && otherErrors.length === 0 &&
          ['READY_FOR_BETA_TESTING', 'IN_BETA_TESTING'].includes(internalBuildState),
      };
    };
    // Give Apple's Internal assignment at least INTERNAL_GRACE_SECS even when processing used up the wait.
    const internalDeadline = waitSecs > 0 ? Math.max(deadline, Date.now() + INTERNAL_GRACE_SECS * 1000) : 0;
    let v = await verify();
    while (v.waitingForInternal && Date.now() < internalDeadline) {
      console.error(`Waiting for Apple to add ${version} (${buildNumber}) to Internal: ${v.internalBuildState}…`);
      await sleep(20_000);
      v = await verify();
    }
    const { autoNotifyEnabled, internalBuildState, externalBuildState, inInternalGroup, inPrivateBetaGroup, errors } = v;
    return {
      ok: errors.length === 0,
      exitCode: errors.length === 0 ? 0 : 1,
      summary: {
        status: errors.length === 0 ? 'DONE' : 'FAILED',
        buildId: b.id, version, buildNumber, autoNotifyEnabled, internalBuildState, externalBuildState,
        inInternalGroup, inPrivateBetaGroup, reviewSubmissionState: reviewState,
        ...(errors.length > 0 && { errors }),
      },
    };
  };

  return { cfg, findApp, declaration, listBuilds, inspectTarget, distribute };
}

async function releaseIos({ version, build }, opts, { asc, app, declaration }) {
  console.log(`\n=== TestFlight: ${version} (${build}) ===`);
  const current = await asc.inspectTarget(app.id, version, build);
  const ignoreFailedIds = new Set();
  let needUpload = false;

  if (current.status === 'NOT_FOUND') {
    needUpload = true;
  } else if (current.status === 'UPLOAD_FAILED') {
    if (!opts.retryIosUpload) {
      console.error(JSON.stringify(current, null, 2));
      die(`Previous TestFlight upload for ${version} (${build}) failed. Fix the issue and re-run with --retry-ios-upload.`);
    }
    current.failedUploadIds.forEach((id) => ignoreFailedIds.add(id));
    console.log(`Previous TestFlight upload(s) failed (${[...ignoreFailedIds].join(', ')}); retrying (--retry-ios-upload).`);
    needUpload = true;
  } else if (current.status === 'UPLOAD_PROCESSING' || current.status === 'PROCESSING' || current.status === 'VALID') {
    console.log(`Build ${version} (${build}) is already on App Store Connect (${current.status}); skipping archive/upload.`);
  } else {
    console.error(JSON.stringify(current, null, 2));
    die(`Unrecoverable App Store Connect status (${current.status}) for ${version} (${build}).`);
  }

  if (needUpload) {
    const archive = path.join(APP, 'build/ios/archive/DoorbellCompanion.xcarchive');
    const authArgs = [
      '-allowProvisioningUpdates',
      '-authenticationKeyPath', asc.cfg.keyPath,
      '-authenticationKeyID', asc.cfg.keyId,
      '-authenticationKeyIssuerID', asc.cfg.issuerId,
    ];
    if (!opts.skipBuild) {
      run(FLUTTER, ['build', 'ios', '--release', '--config-only', '--no-codesign', '--no-pub'], { cwd: APP });
      withExportConfig(declaration, file => {
        run('xcodebuild', ['-quiet', 'archive', '-workspace', 'ios/Runner.xcworkspace', '-scheme', 'Runner',
          '-configuration', 'Release', '-destination', 'generic/platform=iOS', '-archivePath', archive,
          '-xcconfig', file, ...authArgs, `DEVELOPMENT_TEAM=${TEAM_ID}`, 'CODE_SIGN_STYLE=Automatic'], { cwd: APP });
      });
    }
    validateIosArchive(archive, { version, build });
    verifyExportPlist(archive, declaration);
    run('xcodebuild', ['-exportArchive', '-archivePath', archive,
      '-exportPath', path.join(APP, 'build/ios/testflight'),
      '-exportOptionsPlist', 'ios/TestFlightExportOptions.plist', ...authArgs], { cwd: APP });
  }

  if (opts.noWait) {
    console.log('Skipping TestFlight distribution (--no-wait). Finish later with:');
    console.log(`  app/release.mjs --ios --skip-build ${shQuote(opts.notes)}`);
    return;
  }
  const result = await asc.distribute(app, version, build, opts.notes, { waitSecs: WAIT_SECS, ignoreFailedIds });
  console.log(JSON.stringify(result.summary, null, 2));
  if (!result.ok) process.exit(result.exitCode);
}

// --- CLI ---

async function main() {
  const opts = { android: false, ios: false, check: false, skipBuild: false, noWait: false, retryIosUpload: false, allowDirty: false, notes: '' };
  for (const arg of process.argv.slice(2)) {
    if (arg === '-h' || arg === '--help') {
      const lines = fs.readFileSync(fileURLToPath(import.meta.url), 'utf8').split('\n').slice(1);
      const header = lines.slice(0, lines.findIndex((l) => !l.startsWith('//')));
      console.log(header.map((l) => l.replace(/^\/\/ ?/, '')).join('\n'));
      return;
    }
    if (arg === '--android') opts.android = true;
    else if (arg === '--ios') opts.ios = true;
    else if (arg === '--check') opts.check = true;
    else if (arg === '--skip-build') opts.skipBuild = true;
    else if (arg === '--no-wait') opts.noWait = true;
    else if (arg === '--retry-ios-upload') opts.retryIosUpload = true;
    else if (arg === '--allow-dirty') opts.allowDirty = true;
    else if (arg.startsWith('-')) die(`Unknown option: ${arg}`, 2);
    else if (opts.notes) die(`Unexpected extra argument: ${arg}`, 2);
    else opts.notes = arg;
  }
  if (!opts.android && !opts.ios) {
    opts.android = true;
    opts.ios = true;
  }

  const target = parsePubspec();
  console.log(`Target release from app/pubspec.yaml: ${target.version} (${target.build})`);

  if (opts.check) {
    checkFlutter();
    if (opts.android) {
      console.log('\n=== Google Play ===');
      run('gplay', ['auth', 'status', '--account', GPLAY_ACCOUNT]);
      printTracks(listTracks());
    }
    if (opts.ios) {
      console.log('\n=== App Store Connect / TestFlight ===');
      const asc = createAscClient();
      const app = await asc.findApp();
      console.log('iOS encryption declaration:', (await asc.declaration(app.id)).state);
      console.log(JSON.stringify({ appId: app.id, primaryLocale: app.attributes?.primaryLocale, builds: await asc.listBuilds(app.id) }, null, 2));
    }
    return;
  }

  if (!opts.notes) die('Release notes are required. Example: app/release.mjs "Describe what changed."', 2);
  if (!opts.allowDirty && capture('git', ['-C', REPO, 'status', '--porcelain']).trim()) {
    die('Working tree has uncommitted changes. Commit/push first, use a clean worktree, or pass --allow-dirty.');
  }
  checkFlutter();
  if (opts.android) {
    if (process.env.RELAY_BASE_URL) {
      die(`Refusing to release to Google Play with RELAY_BASE_URL set (${process.env.RELAY_BASE_URL}). Unset it first.`);
    }
    if (!capture('gplay', ['auth', 'status', '--account', GPLAY_ACCOUNT]).includes('keyring')) {
      console.error(`Warning: gplay account ${GPLAY_ACCOUNT} is not using keyring backend.`);
    }
    for (const f of ['android/key.properties', 'android/upload-keystore.jks']) {
      if (!fs.existsSync(path.join(APP, f))) die(`Missing ${path.join(APP, f)}`);
    }
  }
  let ios;
  if (opts.ios) {
    const asc = createAscClient();
    const app = await asc.findApp();
    const declaration = await asc.declaration(app.id);
    requireApproval(declaration);
    ios = { asc, app, declaration };
  }
  if (!opts.skipBuild) {
    console.log('\n=== Resolving Flutter dependencies ===');
    run(FLUTTER, ['pub', 'get'], { cwd: APP });
  }
  if (opts.android) releaseAndroid(target, opts);
  if (opts.ios) await releaseIos(target, opts, ios);
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) {
  main().catch((err) => die(err?.message || String(err)));
}
