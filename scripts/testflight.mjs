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
const CONFIG_DIR = process.env.TESTFLIGHT_CONFIG_DIR || path.join(os.homedir(), '.config/doorbell-companion/testflight');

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
  const url = apiPath.startsWith('http') ? apiPath : `https://api.appstoreconnect.apple.com${apiPath}`;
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

async function waitForBuild(appId, version, buildNumber, waitSeconds) {
  const deadline = Date.now() + waitSeconds * 1000;
  let build = await findBuild(appId, version, buildNumber);
  while (Date.now() < deadline && (!build || build.processingState === 'PROCESSING')) {
    const state = build ? build.processingState : 'NOT_YET_LISTED';
    console.error(`Waiting for TestFlight build ${version} (${buildNumber}): ${state}…`);
    await sleep(20_000);
    build = await findBuild(appId, version, buildNumber);
  }
  return build;
}

function parseWaitFlag(args) {
  const idx = args.indexOf('--wait');
  if (idx === -1) return 0;
  const raw = args[idx + 1];
  const seconds = Number(raw);
  if (!Number.isFinite(seconds) || seconds < 0) {
    throw new Error(`Invalid --wait value: ${raw}`);
  }
  return seconds;
}

const [cmd, ...rest] = process.argv.slice(2);

if (!cmd || cmd === '--help' || cmd === '-h') {
  console.log(`Usage:
  node scripts/testflight.mjs builds
  node scripts/testflight.mjs status <version> <buildNumber>
  node scripts/testflight.mjs distribute <version> <buildNumber> <whatsNew> [--wait <seconds>]`);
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
  const waitSeconds = parseWaitFlag(flags);
  const app = await findApp();
  const primaryLocale = app.attributes?.primaryLocale || 'en-US';
  const build = waitSeconds > 0
    ? await waitForBuild(app.id, version, buildNumber, waitSeconds)
    : await findBuild(app.id, version, buildNumber);

  if (!build) {
    console.log(JSON.stringify({ status: 'NOT_FOUND', version, buildNumber }, null, 2));
    process.exit(2);
  }
  if (build.processingState !== 'VALID') {
    console.log(JSON.stringify({ status: build.processingState, build }, null, 2));
    process.exit(3);
  }

  // 1. Save What to Test in the app's primary locale.
  const locs = await asc('GET', `/v1/builds/${build.id}/betaBuildLocalizations`);
  const existingLoc = (locs.data || []).find((l) => l.attributes?.locale === primaryLocale) || locs.data?.[0];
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

  console.log(JSON.stringify({
    status: 'DONE',
    buildId: build.id,
    version,
    buildNumber,
    autoNotifyEnabled: finalDetail?.attributes?.autoNotifyEnabled ?? null,
    internalBuildState: finalDetail?.attributes?.internalBuildState ?? null,
    externalBuildState: finalDetail?.attributes?.externalBuildState ?? null,
    inInternalGroup,
    inPrivateBetaGroup,
    reviewSubmissionState: reviewSubmission?.attributes?.betaReviewState ?? null,
  }, null, 2));
} else {
  throw new Error(`Unknown command "${cmd}". Run with --help for usage.`);
}
