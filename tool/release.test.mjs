import assert from 'node:assert/strict';
import test from 'node:test';
import { existsSync, readFileSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { ensureDeclaration, requireApproval, verifyExportPlist, withExportConfig } from './release/encryption.mjs';
import { app, checkRelay, nextPatch, options, parseVersion } from './release.mjs';
import { githubReleases } from './release/github.mjs';
import { playStore } from './release/play.mjs';
import { testFlight } from './release/testflight.mjs';

const target = { version: '0.1.4', build: 5, previous: 4 };

test('wait for the universal APK for this build and reject ambiguous signing keys', async () => {
  const universal = { generatedUniversalApk: { downloadId: 'universal' } };
  const responses = [[], [{}], [universal], [universal, universal]];
  const play = playStore(app, args => {
    assert.equal(args[args.indexOf('--version-code') + 1], '5');
    if (args[2] === 'list') return JSON.stringify({ generatedApks: responses.shift() });
    assert.deepEqual(args.slice(2, 8), ['download', 'universal', '--version-code', '5', '--dest', 'file.apk']);
    return 'downloaded';
  });
  const download = () => play.downloadApk(target, 'file.apk', () => {});
  assert.equal(await download(), 'downloaded');
  await assert.rejects(download, /Multiple Play signing keys/);
  await assert.rejects(download, /universal APK/);
});

test('release tags are read-only in preview and cannot be moved on resume', () => {
  assert.deepEqual(githubReleases(app, () => '').plan(target, null), { tag: 'v0.1.4', push: true });
  const git = command => { assert.equal(command, 'ls-remote'); return 'abc\trefs/tags/v0.1.4'; };
  const github = githubReleases(app, git);
  assert.equal(github.plan(target, 'abc').push, false);
  assert.throws(() => github.plan(target, 'def'), /Unexpected existing tag/);
  assert.throws(() => github.plan(target, null), /Unexpected existing tag/);
});

test('stage the Play APK before tagging, reuse a draft and never replace existing assets', async () => {
  const calls = [];
  let remote = '', draft;
  const git = (command, ...args) => {
    if (command === 'ls-remote') return remote;
    assert.deepEqual([command, ...args], ['push', '--no-follow-tags', 'origin', 'abc:refs/tags/v0.1.4']);
    calls.push('push');
  };
  const release = (command, tag, ...args) => {
    assert.equal(tag, 'v0.1.4');
    if (command === 'view') {
      if (!draft) throw Object.assign(Error(), { stderr: 'release not found\n' });
      return JSON.stringify(draft);
    }
    assert.ok(args[0].endsWith('/Doorbell-Companion.apk'));
    if (command === 'create') {
      assert.deepEqual(args.slice(1, 4), ['--draft', '--target', 'abc']);
      assert.equal(args[args.indexOf('--title') + 1], `${app.name} ${tag}`);
    }
    calls.push(command);
  };
  const play = { downloadApk: () => calls.push('download') };
  const github = githubReleases(app, git, release);
  const publish = () => github.publish(target, 'abc', 'Notes', play, () => calls.push('guard'));
  await publish();
  assert.deepEqual(calls.splice(0), ['download', 'guard', 'create', 'guard', 'push']);
  draft = { isDraft: true, targetCommitish: 'abc', assets: [] };
  await publish();
  assert.deepEqual(calls.splice(0), ['download', 'guard', 'upload', 'guard', 'push']);
  draft.assets = [{ name: 'Doorbell-Companion.apk', state: 'uploaded' }];
  await publish();
  assert.deepEqual(calls.splice(0), ['guard', 'push']);
  remote = 'abc\trefs/tags/v0.1.4';
  await assert.rejects(github.downloadUrl(target, 'abc'), /still a draft/);
  const url = 'https://example.com/Doorbell-Companion.apk';
  assert.equal(await github.downloadUrl(target, 'abc', () => {
    draft.isDraft = false;
    draft.assets[0].url = url;
  }), url);
  await publish();
  draft.isDraft = true;
  draft.targetCommitish = 'def';
  await assert.rejects(publish(), /existing GitHub release/);
  assert.deepEqual(calls, []);
});

test('an explicit mode is required and conflicting modes fail closed', () => {
  for (const args of [[], ['--resume', '--patch'], ['--android', '--ios', '--patch'],
    ['--dry-run', '--status'], ['--patch', '--unknown']]) {
    assert.throws(() => options(args));
  }
  assert.equal(options(['--dry-run']).mode, 'patch');
  assert.equal(options(['--resume', '--dry-run']).dry, true);
  assert.equal(options(['--patch', '--ios']).android, false);
  assert.equal(options(['--status', '--android']).ios, false);
});

test('one build number clears the local version, Play next code and Apple uploads', () => {
  const local = parseVersion('name: test\nversion: 0.1.3+4\n');
  assert.deepEqual(nextPatch(local, 5, 0), target);
  assert.equal(nextPatch(local, 8, 6).build, 8);
  assert.equal(nextPatch(local, 3, 10).build, 11);
  assert.throws(() => parseVersion('version: 0.1.3'));
  assert.throws(() => nextPatch(local, NaN, 0));
});

const release = code => ({ versionCodes: [String(code)], status: 'completed' });
const tracks = (internal, beta) => [
  { track: 'internal', releases: [release(internal)] },
  { track: 'beta', releases: [release(beta)] },
];

test('a completed release is a no-op, conflicting releases block promotion', () => {
  const play = playStore(app, args => {
    assert.deepEqual(args.slice(0, 2), ['tracks', 'list']);
    return JSON.stringify({ tracks: tracks(5, 5) });
  });
  play.publish(target, null, null, assert.fail);
  for (const list of [tracks(6, 4), tracks(4, 5), tracks(5, 2)]) {
    assert.throws(() => play.plan(list, target));
  }
  const multiple = tracks(5, 4);
  multiple[1].releases.push(release(3));
  assert.throws(() => play.plan(multiple, target));
  const pending = tracks(5, 4);
  pending[1].releases[0].status = 'draft';
  assert.throws(() => play.plan(pending, target));
});

function fakePlay(internal, replaced = 4) {
  const calls = [];
  const play = playStore(app, args => {
    assert.deepEqual(args.slice(-4), ['--account', app.publisher, '--package', app.pkg]);
    if (args[0] === 'tracks') return JSON.stringify({ tracks: tracks(internal, 4) });
    assert.equal(args[args.indexOf('--changes-in-review') + 1], 'error');
    calls.push(args[1] + (args.includes('--dry-run') || args.includes('--plan') ? ' preview' : ''));
    if (args[1] === 'upload') assert.ok(args.includes('--strict-preflight'));
    if (args.includes('--plan')) return JSON.stringify({
      plan: true, from: 'internal', to: 'beta', status: 'completed',
      source: release(5), replaced: [release(replaced)],
    });
  });
  return { calls, publish: () => play.publish(target, 'verified.aab', 'Changes', () => calls.push('guard')) };
}

test('Play checks the payload, promotion plan and commit before publishing', () => {
  const full = fakePlay(4);
  full.publish();
  assert.deepEqual(full.calls, ['upload preview', 'guard', 'upload', 'promote preview', 'guard', 'promote']);
  const retry = fakePlay(5);
  retry.publish();
  assert.deepEqual(retry.calls, ['promote preview', 'guard', 'promote']);
  const changed = fakePlay(5, 6);
  assert.throws(changed.publish, /Unexpected/);
  assert.deepEqual(changed.calls, ['promote preview']);
});

test('Play quota, empty responses and stale active builds never count as published', () => {
  for (const response of ['', Error('quota exceeded'), JSON.stringify({ releases: [
    { activeArtifacts: [{ versionCode: 4 }], releaseLifecycleState: 'RELEASE_LIFECYCLE_STATE_PUBLISHED' },
  ] })]) {
    let calls = 0;
    const play = playStore(app, args => {
      if (args[0] === 'tracks') return JSON.stringify({ tracks: tracks(5, 5) });
      calls++;
      if (response instanceof Error) throw response;
      return response;
    });
    for (const row of play.status(target)) {
      assert.equal(row.rollout, 'completed');
      assert.equal(row.lifecycle, undefined);
      assert.equal(row.check, app.console[row.track]);
    }
    assert.equal(calls, 2);
  }
});

const approved = { id: 'ios-declaration', attributes: {
  platform: 'ios', appEncryptionDeclarationState: 'APPROVED', codeValue: 'test-code',
  exempt: false, availableOnFrenchStore: true, containsThirdPartyCryptography: true,
  containsProprietaryCryptography: false,
} };

test('only use a single approved declaration for this app and pick up approval on the next run', async () => {
  const pending = structuredClone(approved);
  pending.attributes.appEncryptionDeclarationState = 'IN_REVIEW';
  let rows = [pending];
  const apple = testFlight(app, async (method, path) => {
    assert.equal(method, 'GET');
    if (path === 'second') return { data: rows };
    assert.equal(path, `appEncryptionDeclarations?filter[app]=${app.appleId}&limit=200`);
    return { data: [{ attributes: { platform: 'MAC_OS' } }], links: { next: 'second' } };
  });
  const first = await apple.declaration();
  assert.throws(() => requireApproval(first), /IN_REVIEW/);
  rows = [approved];
  assert.equal((await apple.declaration()).code, 'test-code');
  for (const invalid of [[], [pending, approved], [approved, approved],
    ...[{ codeValue: '' }, { codeValue: 'x\nSETTING = bad' }, { exempt: true }, { availableOnFrenchStore: false },
      { appEncryptionDeclarationState: 'EXPIRED' }].map(attrs => [{ id: 'wrong', attributes: { ...approved.attributes, ...attrs } }])]) {
    rows = invalid;
    const result = await apple.declaration();
    assert.throws(() => requireApproval(result), /encryption declaration/);
  }
});

test('refuse exempt builds, conflicting declarations and unconfirmed links before beta distribution', async () => {
  const declaration = { state: 'APPROVED', id: approved.id, code: 'test-code' };
  const b = { id: 'five', encryption: true };
  await assert.rejects(ensureDeclaration(assert.fail, { ...b, encryption: false }, declaration), /exempt/);
  const mismatch = async method => {
    assert.equal(method, 'GET');
    return { data: { ...approved, id: 'other' } };
  };
  await assert.rejects(ensureDeclaration(mismatch, b, declaration), /Unexpected/);
  const missing = async () => ({ data: null });
  await assert.rejects(ensureDeclaration(missing, b, declaration), /missing/);
  const unconfirmed = async (method, path) => {
    assert.equal(method, 'GET');
    return { data: path.includes('?fields') ? { attributes: {} } : approved };
  };
  await assert.rejects(ensureDeclaration(unconfirmed, b, declaration), /not confirmed/);
});

test('temporary Xcode settings are removed on failure and the archive must contain the approved code', t => {
  const declaration = { state: 'APPROVED', id: approved.id, code: 'test-code' };
  let path;
  assert.throws(() => withExportConfig(declaration, file => {
    path = file;
    assert.equal(readFileSync(file, 'utf8'), 'EXPORT_COMPLIANCE_CODE = test-code\n');
    throw Error('archive failed');
  }), /archive failed/);
  assert.ok(!existsSync(path));
  if (process.platform !== 'darwin') return;
  const archive = mkdtempSync(join(tmpdir(), 'archive-test-'));
  t.after(() => rmSync(archive, { recursive: true, force: true }));
  const dir = join(archive, 'Products/Applications/Runner.app');
  mkdirSync(dir, { recursive: true });
  const template = readFileSync(new URL('../app/ios/Runner/Info.plist', import.meta.url), 'utf8');
  for (const code of ['', '$(EXPORT_COMPLIANCE_CODE)', 'other', declaration.code]) {
    writeFileSync(join(dir, 'Info.plist'), template.replace('$(EXPORT_COMPLIANCE_CODE)', code));
    if (code === declaration.code) verifyExportPlist(archive, declaration);
    else assert.throws(() => verifyExportPlist(archive, declaration), /export compliance/);
  }
});

const build = { id: 'five', attributes: { version: '5', processingState: 'VALID' } };
const groups = { internal: 'staff', external: 'private' };

test('Apple checks bundle identity and distinguishes private and public beta groups', async () => {
  const fake = async (_, path) => ({ data: path.includes('/betaGroups') ? [
    { id: 'staff', attributes: { name: 'Internal', isInternalGroup: true } },
    { id: 'public', attributes: { name: 'Public Beta', isInternalGroup: false } },
    { id: 'private', attributes: { name: 'Private Beta', isInternalGroup: false } },
  ] : { id: app.appleId, attributes: { bundleId: app.pkg } } });
  assert.deepEqual(await testFlight(app, fake).groups(), groups);
  const publicApp = { ...app, externalGroup: 'Public Beta' };
  assert.equal((await testFlight(publicApp, fake).groups()).external, 'public');
  await assert.rejects(testFlight({ ...app, pkg: 'other' }, fake).groups(), /Wrong/);
  await assert.rejects(testFlight({ ...app, externalGroup: 'Internal' }, fake).groups(), /Expected/);
});

test('Apple numbering includes paginated uploads before a build appears', async () => {
  let state = 'PROCESSING';
  const apple = testFlight(app, async (_, path) => {
    if (path === 'second') return { data: [{ attributes: { cfBundleVersion: '5', state: { state } } }] };
    assert.ok(path.includes(target.version));
    if (path.startsWith('builds?')) return { data: [{ attributes: { version: '3' } }] };
    return { data: [], links: { next: 'second' } };
  });
  assert.equal((await apple.inventory(target.version)).highest, 5);
  assert.equal((await apple.inspect(target)).state, 'PROCESSING');
  state = 'FAILED';
  assert.equal((await apple.inspect(target)).state, 'FAILED');
  assert.equal((await apple.inspect({ ...target, build: 6 })).state, 'ABSENT');
});

test('TestFlight configures and submits a valid build once, preserving existing notes on retry', async () => {
  const writes = [];
  const current = structuredClone(build);
  let link = null;
  const detail = { id: 'detail', attributes: { internalBuildState: 'IN_BETA_TESTING', externalBuildState: 'READY_FOR_BETA_SUBMISSION' } };
  const notes = [];
  const external = [];
  let review = null;
  const apple = testFlight(app, async (method, path, body) => {
    if (method === 'GET') {
      if (path.startsWith('builds?')) return { data: [current] };
      if (path.startsWith('appEncryptionDeclarations?')) return { data: [approved] };
      if (path === 'builds/five/appEncryptionDeclaration') return { data: link };
      if (path.startsWith('builds/five?fields')) return { data: current };
      if (path.includes('/buildUploads?')) return { data: [] };
      if (path.endsWith('/betaBuildLocalizations')) return { data: notes };
      if (path.endsWith('/buildBetaDetail')) return { data: detail };
      if (path.startsWith('betaGroups/private/')) return { data: external };
      if (path.startsWith('betaGroups/staff/')) return { data: [current] };
      if (path.endsWith('/betaAppReviewSubmission')) return { data: review };
      assert.fail(path);
    }
    writes.push(method + ' ' + path);
    if (path === 'builds/five/relationships/appEncryptionDeclaration') {
      assert.deepEqual(body, { type: 'appEncryptionDeclarations', id: approved.id });
      link = approved;
      current.attributes.usesNonExemptEncryption = true;
    }
    if (path === 'betaBuildLocalizations') notes.push(body);
    if (path === 'buildBetaDetails/detail') Object.assign(detail.attributes, body.attributes);
    if (path === 'betaGroups/private/relationships/builds') external.push(...body);
    if (path === 'betaAppReviewSubmissions') review = { attributes: { betaReviewState: 'WAITING_FOR_REVIEW' } };
  });
  await apple.distribute(target, groups, 'Try the player');
  await apple.distribute(target, groups, 'Changed');
  assert.deepEqual(writes, ['PATCH builds/five/relationships/appEncryptionDeclaration', 'POST betaBuildLocalizations', 'PATCH buildBetaDetails/detail',
    'POST betaGroups/private/relationships/builds', 'POST betaAppReviewSubmissions']);
  assert.deepEqual(notes[0].attributes, { locale: 'en-GB', whatsNew: 'Try the player' });
  assert.deepEqual(external, [{ type: 'builds', id: 'five' }]);
  const status = await apple.status(target, groups);
  assert.equal(status.encryption, true);
  assert.equal(status.declarationLinked, true);
  assert.equal(status.declarationState, 'APPROVED');
  assert.ok(!JSON.stringify(status).includes(approved.attributes.codeValue));
  assert.equal(status.autoNotifyEnabled, true);
  assert.equal(status.review, 'WAITING_FOR_REVIEW');
  assert.ok(status.internal && status.external);
});

test('release settings target Doorbell Companion and block relay overrides', () => {
  assert.equal(app.pkg, 'nl.niek.doorbellcompanion');
  assert.equal(app.appleId, '6839501329');
  assert.equal(app.repo, 'Niek/doorbell-companion');
  assert.equal(app.externalGroup, 'Private Beta');
  checkRelay({});
  for (const key of ['RELAY_BASE_URL', 'ORG_GRADLE_PROJECT_RELAY_BASE_URL', 'ORG_GRADLE_PROJECT_relayBaseUrl']) {
    assert.throws(() => checkRelay({ [key]: 'https://example.invalid' }), /relay URL override/);
  }
});
