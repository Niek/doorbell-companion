import { sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { declarationFor, ensureDeclaration, linkedDeclaration, matchesDeclaration } from './encryption.mjs';

export function appleKey(directory) {
  const config = readFileSync(join(directory, 'config'), 'utf8');
  function setting(name) {
    const value = config.match(new RegExp('^(?:export\\s+)?' + name + '\\s*=\\s*["\\\']?([a-zA-Z0-9-]+)', 'm'))?.[1];
    if (!value) throw Error(`Missing ${name} in TestFlight config`);
    return value;
  }
  const keyId = setting('ASC_KEY_ID');
  return { keyId, issuer: setting('ASC_ISSUER_ID'), path: join(directory, 'AuthKey_' + keyId + '.p8') };
}

export function appleRequest(key) {
  const privateKey = readFileSync(key.path);
  const origin = 'https://api.appstoreconnect.apple.com';
  return async (method, path, data) => {
    const url = new URL(path, origin + '/v1/');
    if (url.origin !== origin || !url.pathname.startsWith('/v1/')) throw Error('Unexpected Apple API URL');
    const iat = Math.floor(Date.now() / 1000);
    const claims = [
      { alg: 'ES256', kid: key.keyId, typ: 'JWT' },
      { iss: key.issuer, iat, exp: iat + 900, aud: 'appstoreconnect-v1' },
    ].map(part => Buffer.from(JSON.stringify(part)).toString('base64url')).join('.');
    const signature = sign('sha256', Buffer.from(claims), { key: privateKey, dsaEncoding: 'ieee-p1363' });
    const res = await fetch(url, {
      method, redirect: 'error', signal: AbortSignal.timeout(30000),
      headers: { Authorization: 'Bearer ' + claims + '.' + signature.toString('base64url'), 'Content-Type': 'application/json' },
      body: data ? JSON.stringify({ data }) : undefined,
    });
    if (res.status === 404 && method === 'GET' && url.pathname.endsWith('/betaAppReviewSubmission')) return { data: null };
    if (!res.ok) {
      const errors = await res.json().catch(() => ({}));
      throw Error(`Apple ${method} ${url.pathname} HTTP ${res.status} ${errors.errors?.[0]?.detail ?? ''}`);
    }
    return res.status === 204 ? {} : res.json();
  };
}

export function testFlight(app, request) {
  const get = async path => (await request('GET', path)).data;
  async function all(path) {
    const rows = [];
    while (path) {
      const page = await request('GET', path);
      rows.push(...page.data);
      path = page.links?.next;
    }
    return rows;
  }

  const declaration = () => declarationFor(app.appleId, all);

  async function groups() {
    const identity = await get('apps/' + app.appleId);
    if (identity.id !== app.appleId || identity.attributes.bundleId !== app.pkg) throw Error('Wrong TestFlight app');
    const list = await all(`apps/${app.appleId}/betaGroups?limit=200`);
    function group(name, internal) {
      const matches = list.filter(g => g.attributes.name === name && g.attributes.isInternalGroup === internal);
      if (matches.length !== 1) throw Error(`Expected exactly one TestFlight group named ${name}`);
      return matches[0].id;
    }
    return { internal: group('Internal', true), external: group(app.externalGroup, false) };
  }

  async function inventory(version) {
    const [builds, uploads] = await Promise.all([
      all(`builds?filter[app]=${app.appleId}&filter[preReleaseVersion.version]=${version}&limit=200`),
      all(`apps/${app.appleId}/buildUploads?filter[cfBundleShortVersionString]=${version}&filter[platform]=IOS&limit=200`),
    ]);
    const numbers = [...builds.map(b => b.attributes.version), ...uploads.map(u => u.attributes.cfBundleVersion)];
    if (numbers.some(n => !/^\d+$/.test(n))) throw Error('Non-integer Apple build number. Review App Store Connect.');
    return { builds, uploads, highest: Math.max(0, ...numbers.map(Number)) };
  }

  async function inspect(target) {
    const { builds, uploads } = await inventory(target.version);
    const build = builds.find(b => b.attributes.version === String(target.build));
    if (build) return { state: build.attributes.processingState, id: build.id, encryption: build.attributes.usesNonExemptEncryption };
    const pending = uploads.filter(u => u.attributes.cfBundleVersion === String(target.build));
    if (!pending.length) return { state: 'ABSENT' };
    return { state: pending.every(u => u.attributes.state?.state === 'FAILED') ? 'FAILED' : 'PROCESSING' };
  }

  const details = id => get(`builds/${id}/buildBetaDetail`);
  const review = id => get(`builds/${id}/betaAppReviewSubmission`);
  const has = async (group, id) => (await all(`betaGroups/${group}/builds?limit=200`)).some(b => b.id === id);
  const notesFor = async id => (await all(`builds/${id}/betaBuildLocalizations`)).find(l => l.attributes.locale === app.locale);
  const patch = (type, id, attributes) => request('PATCH', `${type}/${id}`, { type, id, attributes });

  async function status(target, groups) {
    const [build, approved] = await Promise.all([inspect(target), declaration()]);
    build.declarationState = approved.state;
    if (build.state !== 'VALID') return build;
    const { id } = build;
    const [detail, internal, external, loc, submission, link] = await Promise.all([
      details(id), has(groups.internal, id), has(groups.external, id), notesFor(id), review(id), linkedDeclaration(request, id),
    ]);
    return { ...build, declarationLinked: matchesDeclaration(link, approved), internal, group: app.externalGroup, external, ...detail.attributes,
      notes: Boolean(loc?.attributes.whatsNew), review: submission?.attributes.betaReviewState ?? null };
  }

  async function distribute(target, groups, notes) {
    const deadline = Date.now() + 600000;
    let build = await inspect(target);
    while (['ABSENT', 'PROCESSING'].includes(build.state) && Date.now() < deadline) {
      console.log('Waiting for TestFlight processing…');
      await sleep(20000);
      build = await inspect(target);
    }
    if (build.state !== 'VALID') throw Error(`TestFlight build is ${build.state}. Check --status before resuming.`);
    const { id } = build;
    const relationships = { build: { data: { type: 'builds', id } } };
    await ensureDeclaration(request, build, await declaration());

    const loc = await notesFor(id);
    if (!loc?.attributes.whatsNew) {
      if (!notes) throw Error('Provide --notes for TestFlight');
      if (loc) await patch('betaBuildLocalizations', loc.id, { whatsNew: notes });
      else await request('POST', 'betaBuildLocalizations', {
        type: 'betaBuildLocalizations', attributes: { locale: app.locale, whatsNew: notes }, relationships,
      });
    }
    const detail = await details(id);
    if (!detail.attributes.autoNotifyEnabled) await patch('buildBetaDetails', detail.id, { autoNotifyEnabled: true });
    if (!await has(groups.external, id)) {
      await request('POST', `betaGroups/${groups.external}/relationships/builds`, [{ type: 'builds', id }]);
    }
    if ((await details(id)).attributes.externalBuildState === 'READY_FOR_BETA_SUBMISSION' && !await review(id)) {
      await request('POST', 'betaAppReviewSubmissions', { type: 'betaAppReviewSubmissions', relationships });
    }
    // Apple assigns Internal asynchronously. The accepted states depend on the app.
    const until = Date.now() + 180000;
    while (Date.now() < until) {
      if (await has(groups.internal, id) && app.internalStates.includes((await details(id)).attributes.internalBuildState)) break;
      await sleep(15000);
    }
  }
  return { groups, declaration, inventory, inspect, status, distribute };
}
