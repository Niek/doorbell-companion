#!/usr/bin/env node
// App Store Connect API helper for Doorbell Companion TestFlight releases.
// Zero external dependencies; uses Node.js built-in crypto for ES256 JWT signing.
//
// Usage:
//   node scripts/testflight.mjs builds
//   node scripts/testflight.mjs status <version> <buildNumber>
//   node scripts/testflight.mjs distribute <version> <buildNumber> <whatsNew> [--wait <seconds>]

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const BUNDLE_ID = 'nl.niek.doorbellcompanion';
const API_BASE = (process.env.ASC_API_BASE_URL || 'https://api.appstoreconnect.apple.com').replace(/\/+$/, '');
const CONFIG_DIR = process.env.TESTFLIGHT_CONFIG_DIR || path.join(os.homedir(), '.config/doorbell-companion/testflight');
const ACCEPTABLE_EXTERNAL_STATES = new Set([
  'WAITING_FOR_BETA_REVIEW',
  'IN_BETA_REVIEW',
  'BETA_APPROVED',
  'IN_BETA_TESTING',
]);

function loadConfig() {
  const configPath = path.join(CONFIG_DIR, 'config');
  if (!fs.existsSync(configPath)) {
    throw new Error(`Missing TestFlight config at ${configPath}`);
  }
  const env = {};
  for (const line of fs.readFileSync(configPath, 'utf8').split(/\r?\n/)) {
    const match = line.match(/^\s*(?:export\s+)?([A-Z0-9_]+)\s*=\s*["']?([^"'\s#]+)["']?/);
    if (match) env[match[1]] = match[2];
  }
  const keyId = env.ASC_KEY_ID;
  const issuerId = env.ASC_ISSUER_ID;
  if (!keyId || !issuerId) {
    throw new Error(`ASC_KEY_ID and ASC_ISSUER_ID must be set in ${configPath}`);
  }
  const keyPath = path.join(CONFIG_DIR, `AuthKey_${keyId}.p8`);
  if (!fs.existsSync(keyPath)) {
    throw new Error(`Missing App Store Connect private key at ${keyPath}`);
  }
  return { keyId, issuerId, privateKey: fs.readFileSync(keyPath, 'utf8') };
}

const config = loadConfig();

function makeJwt() {
  const now = Math.floor(Date.now() / 1000);
  const header = Buffer.from(JSON.stringify({ alg: 'ES256', kid: config.keyId, typ: 'JWT' })).toString('base64url');
  const payload = Buffer.from(JSON.stringify({
    iss: config.issuerId,
    iat: now,
    exp: now + 900,
    aud: 'appstoreconnect-v1',
  })).toString('base64url');
  const unsigned = `${header}.${payload}`;
  const sig = crypto.sign('sha256', Buffer.from(unsigned), {
    key: config.privateKey,
    dsaEncoding: 'ieee-p1363',
  });
  return `${unsigned}.${sig.toString('base64url')}`;
}

async function asc(method, apiPath, body) {
  const url = apiPath.startsWith('http') ? apiPath : `${API_BASE}${apiPath}`;
  const res = await fetch(url, {
    method,
    headers: {
      Authorization: `Bearer ${makeJwt()}`,
      'Content-Type': 'application/json',
    },
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  const data = text ? JSON.parse(text) : null;
  if (!res.ok) {
    throw new Error(`ASC ${method} ${apiPath} -> HTTP ${res.status}: ${text}`);
  }
  return data;
}

function mapBuild(b, included) {
  const prvRef = b.relationships?.preReleaseVersion?.data;
  const prv = prvRef ? included.get(`${prvRef.type}:${prvRef.id}`) : null;
  const detailRef = b.relationships?.buildBetaDetail?.data;
  const detail = detailRef ? included.get(`${detailRef.type}:${detailRef.id}`) : null;
  return {
    id: b.id,
    version: prv?.attributes?.version ?? null,
    buildNumber: b.attributes?.version ?? null,
    processingState: b.attributes?.processingState ?? null,
    uploadedDate: b.attributes?.uploadedDate ?? null,
    autoNotifyEnabled: detail?.attributes?.autoNotifyEnabled ?? null,
    internalBuildState: detail?.attributes?.internalBuildState ?? null,
    externalBuildState: detail?.attributes?.externalBuildState ?? null,
  };
}

function mapBuildUpload(u) {
  return {
    id: u.id,
    version: u.attributes?.cfBundleShortVersionString ?? null,
    buildNumber: u.attributes?.cfBundleVersion ?? null,
    platform: u.attributes?.platform ?? null,
    state: u.attributes?.state?.state ?? null,
    errors: u.attributes?.state?.errors ?? [],
    warnings: u.attributes?.state?.warnings ?? [],
    createdDate: u.attributes?.createdDate ?? null,
    uploadedDate: u.attributes?.uploadedDate ?? null,
  };
}

async function findApp() {
  const apps = await asc('GET', `/v1/apps?filter[bundleId]=${encodeURIComponent(BUNDLE_ID)}`);
  const app = apps.data?.[0];
  if (!app) throw new Error(`App ${BUNDLE_ID} not found in App Store Connect`);
  return app;
}

async function listRecentBuilds(appId, limit = 10) {
  const res = await asc(
    'GET',
    `/v1/builds?filter[app]=${appId}&include=preReleaseVersion,buildBetaDetail&sort=-uploadedDate&limit=${limit}`,
  );
  const included = new Map((res.included || []).map((x) => [`${x.type}:${x.id}`, x]));
  return (res.data || []).map((b) => mapBuild(b, included));
}

async function findBuild(appId, version, buildNumber) {
  const params = new URLSearchParams({
    'filter[app]': appId,
    'filter[preReleaseVersion.version]': version,
    'filter[version]': buildNumber,
    include: 'preReleaseVersion,buildBetaDetail',
    limit: '5',
  });
  const res = await asc('GET', `/v1/builds?${params.toString()}`);
  const included = new Map((res.included || []).map((x) => [`${x.type}:${x.id}`, x]));
  const builds = (res.data || []).map((b) => mapBuild(b, included));
  return builds.find((b) => b.version === version && b.buildNumber === buildNumber) ?? null;
}

async function listMatchingBuildUploads(appId, version, buildNumber) {
  const params = new URLSearchParams({
    'filter[cfBundleShortVersionString]': version,
    'filter[cfBundleVersion]': buildNumber,
    'filter[platform]': 'IOS',
    limit: '200',
  });
  const uploads = [];
  let nextUrl = `/v1/apps/${appId}/buildUploads?${params.toString()}`;
  while (nextUrl) {
    const res = await asc('GET', nextUrl);
    for (const u of (res.data || []).map(mapBuildUpload)) {
      if (u.version === version && u.buildNumber === buildNumber) uploads.push(u);
    }
    nextUrl = res.links?.next || null;
  }
  return uploads.sort((a, b) => String(b.createdDate || '').localeCompare(String(a.createdDate || '')));
}

async function findBuildUpload(appId, version, buildNumber, ignoreUploadIds = new Set()) {
  const uploads = (await listMatchingBuildUploads(appId, version, buildNumber))
    .filter((u) => !(u.state === 'FAILED' && ignoreUploadIds.has(u.id)));
  if (uploads.length === 0) return null;
  // Prefer an active/complete upload over an earlier failed attempt; otherwise return the most recent one.
  return uploads.find((u) => u.state !== 'FAILED') ?? uploads[0];
}

async function findBetaGroups(appId) {
  const groupsRes = await asc('GET', `/v1/apps/${appId}/betaGroups?limit=50`);
  const groups = groupsRes.data || [];
  return {
    internal: groups.find((g) => g.attributes?.name === 'Internal') ?? null,
    privateBeta: groups.find((g) => g.attributes?.name === 'Private Beta') ?? null,
  };
}

async function groupHasBuild(groupId, buildId) {
  let nextUrl = `/v1/betaGroups/${groupId}/builds?limit=200`;
  while (nextUrl) {
    const res = await asc('GET', nextUrl);
    if ((res.data || []).some((b) => b.id === buildId)) return true;
    nextUrl = res.links?.next || null;
  }
  return false;
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitForBuild(appId, version, buildNumber, waitSeconds, ignoreUploadIds = new Set()) {
  const deadline = Date.now() + waitSeconds * 1000;
  let build = await findBuild(appId, version, buildNumber);
  let upload = build ? null : await findBuildUpload(appId, version, buildNumber, ignoreUploadIds);
  while (Date.now() < deadline && (!build || build.processingState === 'PROCESSING')) {
    if (!build && upload?.state === 'FAILED') {
      return { build: null, upload };
    }
    const state = build
      ? build.processingState
      : (upload ? `UPLOAD_${upload.state}` : 'NOT_YET_LISTED');
    console.error(`Waiting for TestFlight build ${version} (${buildNumber}): ${state}…`);
    await sleep(20_000);
    build = await findBuild(appId, version, buildNumber);
    upload = build ? null : await findBuildUpload(appId, version, buildNumber, ignoreUploadIds);
  }
  return { build, upload };
}

function parseDistributeFlags(args) {
  let waitSeconds = 0;
  const ignoreUploadIds = new Set();
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === '--wait') {
      const raw = args[++i];
      const seconds = Number(raw);
      if (!Number.isFinite(seconds) || seconds < 0) {
        throw new Error(`Invalid --wait value: ${raw}`);
      }
      waitSeconds = seconds;
    } else if (args[i] === '--ignore-upload') {
      const id = args[++i];
      if (!id) throw new Error('Missing value for --ignore-upload');
      ignoreUploadIds.add(id);
    } else {
      throw new Error(`Unknown flag: ${args[i]}`);
    }
  }
  return { waitSeconds, ignoreUploadIds };
}

const [cmd, ...rest] = process.argv.slice(2);

if (!cmd || cmd === '--help' || cmd === '-h') {
  console.log(`Usage:
  node scripts/testflight.mjs builds
  node scripts/testflight.mjs status <version> <buildNumber>
  node scripts/testflight.mjs distribute <version> <buildNumber> <whatsNew> [--wait <seconds>] [--ignore-upload <id>]`);
  process.exit(0);
}

if (cmd === 'builds') {
  const app = await findApp();
  const builds = await listRecentBuilds(app.id);
  console.log(JSON.stringify({ appId: app.id, primaryLocale: app.attributes?.primaryLocale, builds }, null, 2));
} else if (cmd === 'status') {
  const [version, buildNumber] = rest;
  if (!version || !buildNumber) {
    throw new Error('Usage: node scripts/testflight.mjs status <version> <buildNumber>');
  }
  const app = await findApp();
  const build = await findBuild(app.id, version, buildNumber);
  if (!build) {
    const uploads = await listMatchingBuildUploads(app.id, version, buildNumber);
    const upload = uploads.find((u) => u.state !== 'FAILED') ?? uploads[0] ?? null;
    if (upload) {
      const status = upload.state === 'FAILED' ? 'UPLOAD_FAILED' : 'UPLOAD_PROCESSING';
      const failedUploadIds = uploads.filter((u) => u.state === 'FAILED').map((u) => u.id);
      console.log(JSON.stringify({
        status,
        version,
        buildNumber,
        upload,
        ...(failedUploadIds.length > 0 && { failedUploadIds }),
      }, null, 2));
      process.exit(0);
    }
    console.log(JSON.stringify({ status: 'NOT_FOUND', version, buildNumber }, null, 2));
    process.exit(0);
  }
  const groups = await findBetaGroups(app.id);
  const inInternalGroup = groups.internal ? await groupHasBuild(groups.internal.id, build.id) : false;
  const inPrivateBetaGroup = groups.privateBeta ? await groupHasBuild(groups.privateBeta.id, build.id) : false;
  console.log(JSON.stringify({
    status: build.processingState,
    build,
    inInternalGroup,
    inPrivateBetaGroup,
  }, null, 2));
} else if (cmd === 'distribute') {
  const [version, buildNumber, whatsNew, ...flags] = rest;
  if (!version || !buildNumber || !whatsNew) {
    throw new Error('Usage: node scripts/testflight.mjs distribute <version> <buildNumber> <whatsNew> [--wait <seconds>]');
  }
  const { waitSeconds, ignoreUploadIds } = parseDistributeFlags(flags);
  const app = await findApp();
  const primaryLocale = app.attributes?.primaryLocale || 'en-US';
  const { build, upload } = waitSeconds > 0
    ? await waitForBuild(app.id, version, buildNumber, waitSeconds, ignoreUploadIds)
    : {
      build: await findBuild(app.id, version, buildNumber),
      upload: null,
    };

  if (!build) {
    const activeUpload = upload ?? await findBuildUpload(app.id, version, buildNumber, ignoreUploadIds);
    if (activeUpload) {
      const status = activeUpload.state === 'FAILED' ? 'UPLOAD_FAILED' : 'UPLOAD_PROCESSING';
      console.log(JSON.stringify({ status, version, buildNumber, upload: activeUpload }, null, 2));
      process.exit(activeUpload.state === 'FAILED' ? 1 : 3);
    }
    console.log(JSON.stringify({ status: 'NOT_FOUND', version, buildNumber }, null, 2));
    process.exit(2);
  }
  if (build.processingState !== 'VALID') {
    console.log(JSON.stringify({ status: build.processingState, build }, null, 2));
    process.exit(build.processingState === 'PROCESSING' ? 3 : 1);
  }

  // 1. Save What to Test in the app's primary locale without overwriting other locales.
  const locs = await asc('GET', `/v1/builds/${build.id}/betaBuildLocalizations`);
  const existingLoc = (locs.data || []).find((l) => l.attributes?.locale === primaryLocale);
  if (existingLoc) {
    if (existingLoc.attributes?.whatsNew !== whatsNew) {
      await asc('PATCH', `/v1/betaBuildLocalizations/${existingLoc.id}`, {
        data: {
          type: 'betaBuildLocalizations',
          id: existingLoc.id,
          attributes: { whatsNew },
        },
      });
    }
  } else {
    await asc('POST', '/v1/betaBuildLocalizations', {
      data: {
        type: 'betaBuildLocalizations',
        attributes: { locale: primaryLocale, whatsNew },
        relationships: { build: { data: { type: 'builds', id: build.id } } },
      },
    });
  }

  // 2. Enable automatic tester notification.
  const detail = (await asc('GET', `/v1/builds/${build.id}/buildBetaDetail`)).data;
  if (detail && detail.attributes?.autoNotifyEnabled !== true) {
    await asc('PATCH', `/v1/buildBetaDetails/${detail.id}`, {
      data: {
        type: 'buildBetaDetails',
        id: detail.id,
        attributes: { autoNotifyEnabled: true },
      },
    });
  }

  // 3. Add build to Private Beta if missing.
  const groups = await findBetaGroups(app.id);
  if (!groups.privateBeta) throw new Error('Private Beta group not found in App Store Connect');
  if (!(await groupHasBuild(groups.privateBeta.id, build.id))) {
    await asc('POST', `/v1/betaGroups/${groups.privateBeta.id}/relationships/builds`, {
      data: [{ type: 'builds', id: build.id }],
    });
  }

  // 4. Submit for external beta review if required.
  const refreshedDetail = (await asc('GET', `/v1/builds/${build.id}/buildBetaDetail`)).data;
  let reviewSubmission = null;
  if (refreshedDetail?.attributes?.externalBuildState === 'READY_FOR_BETA_SUBMISSION') {
    const existingSub = await asc('GET', `/v1/builds/${build.id}/betaAppReviewSubmission`).catch(() => null);
    if (existingSub?.data?.id) {
      reviewSubmission = existingSub.data;
    } else {
      const created = await asc('POST', '/v1/betaAppReviewSubmissions', {
        data: {
          type: 'betaAppReviewSubmissions',
          relationships: { build: { data: { type: 'builds', id: build.id } } },
        },
      });
      reviewSubmission = created.data;
    }
  }

  // 5. Verify final state across Internal and Private Beta.
  const finalDetail = (await asc('GET', `/v1/builds/${build.id}/buildBetaDetail`)).data;
  const inInternalGroup = groups.internal ? await groupHasBuild(groups.internal.id, build.id) : false;
  const inPrivateBetaGroup = await groupHasBuild(groups.privateBeta.id, build.id);
  const autoNotifyEnabled = finalDetail?.attributes?.autoNotifyEnabled ?? null;
  const internalBuildState = finalDetail?.attributes?.internalBuildState ?? null;
  const externalBuildState = finalDetail?.attributes?.externalBuildState ?? null;

  const errors = [];
  if (!inInternalGroup) errors.push('Build is not in the Internal beta group');
  if (internalBuildState !== 'IN_BETA_TESTING') {
    errors.push(`Expected internalBuildState=IN_BETA_TESTING, got ${internalBuildState}`);
  }
  if (!inPrivateBetaGroup) errors.push('Build is not in the Private Beta group');
  if (autoNotifyEnabled !== true) errors.push(`Expected autoNotifyEnabled=true, got ${autoNotifyEnabled}`);
  if (!ACCEPTABLE_EXTERNAL_STATES.has(externalBuildState)) {
    errors.push(`Unexpected externalBuildState=${externalBuildState}`);
  }

  const summary = {
    status: errors.length === 0 ? 'DONE' : 'FAILED',
    buildId: build.id,
    version,
    buildNumber,
    autoNotifyEnabled,
    internalBuildState,
    externalBuildState,
    inInternalGroup,
    inPrivateBetaGroup,
    reviewSubmissionState: reviewSubmission?.attributes?.betaReviewState ?? null,
    ...(errors.length > 0 && { errors }),
  };
  console.log(JSON.stringify(summary, null, 2));
  if (errors.length > 0) process.exit(1);
} else {
  throw new Error(`Unknown command "${cmd}". Run with --help for usage.`);
}
