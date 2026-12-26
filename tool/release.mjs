#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline/promises';
import { setTimeout as sleep } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { verifyArchive, verifyBundle } from './release/artifacts.mjs';
import { requireApproval, withExportConfig } from './release/encryption.mjs';
import { githubReleases } from './release/github.mjs';
import { playStore } from './release/play.mjs';
import { appleKey, appleRequest, testFlight } from './release/testflight.mjs';
import { prepareTools, workflowVersions } from './release/toolchain.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const dir = join(root, 'app');
const pubspec = join(dir, 'pubspec.yaml');
const aab = join(dir, 'build/app/outputs/bundle/release/app-release.aab');
const archive = join(dir, 'build/ios/archive/DoorbellCompanion.xcarchive');
const consoleUrl = 'https://play.google.com/console/';
export const app = Object.freeze({
  pkg: 'nl.niek.doorbellcompanion', publisher: 'doorbell-play-publisher',
  uploadCertificate: 'DB:14:CF:9F:3F:EE:E2:5C:9C:EF:F0:35:A8:38:E3:B0:4D:F9:02:A0:FB:DA:7E:E4:F4:2A:89:A2:1F:24:1A:78',
  appleId: '6839501329', team: 'N577R5DT64', externalGroup: 'Private Beta',
  name: 'Doorbell Companion', repo: 'Niek/doorbell-companion',
  internalStates: ['IN_BETA_TESTING'], locale: 'en-GB',
  console: { internal: consoleUrl, beta: consoleUrl },
});

const usage = `Doorbell Companion releases (Node 22+, macOS)
  node tool/release.mjs --dry-run                      Preview the next patch and changes
  node tool/release.mjs --patch --notes "Changes"      Test, bump, push and release (Android also tags for GitHub)
  node tool/release.mjs --resume --notes "Changes"     Finish the current pushed release
  node tool/release.mjs --status                       Read current build and group states
  node tool/release.mjs --prepare-tools                Cache workflow SDKs
  node tool/release.mjs --verify-artifacts             Check existing AAB and archive locally
Options
  --android or --ios   Limit delivery to one platform (patch numbering checks both)
  --dry-run            Preview --patch or --resume without modifying Git or stores
  --what-to-test TEXT  Separate en-GB TestFlight instructions (defaults to --notes)`;

export function options(args) {
  const flags = ['android','ios','patch','resume','status','dry-run','prepare-tools','verify-artifacts'];
  const { values: v } = parseArgs({ args, options: {
    ...Object.fromEntries(flags.map(name => [name, { type: 'boolean' }])),
    help: { type: 'boolean', short: 'h' }, notes: { type: 'string' }, 'what-to-test': { type: 'string' },
  } });
  if (v.help) return { help: true };
  const modes = ['patch','resume','status','prepare-tools','verify-artifacts'].filter(k => v[k]);
  const dry = Boolean(v['dry-run']);
  const mode = modes[0] ?? (dry ? 'patch' : null);
  if (!mode || modes.length > 1 || v.android && v.ios || dry && !['patch','resume'].includes(mode)) throw Error(usage);
  return { mode, dry, android: !v.ios, ios: !v.android, notes: v.notes?.trim(), test: v['what-to-test']?.trim() };
}

const versionLine = /^version: (\d+\.\d+\.\d+)\+(\d+)$/m;
export function parseVersion(text) {
  const match = text.match(versionLine);
  if (!match) throw Error('Expected pubspec version X.Y.Z+N');
  return { version: match[1], build: Number(match[2]) };
}

export function nextPatch(current, playNext, appleHighest) {
  const version = current.version.replace(/\d+$/, n => String(Number(n) + 1));
  const build = Math.max(current.build + 1, playNext, appleHighest + 1);
  if (!Number.isSafeInteger(build) || build > 2100000000) throw Error('Invalid build number');
  return { version, build };
}

const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
const github = githubReleases(app, git);
let buildEnv;
const run = (cmd, ...args) => {
  try { execFileSync(cmd, args, { cwd: dir, stdio: 'inherit', env: buildEnv }); }
  catch { throw Error(`${cmd} ${args[0]} failed`); } // Never log Xcode auth arguments.
};
const subject = t => `Bump ${app.name} to ${t.version} (${t.build})`;

function playHistory() {
  const versions = git('log', '--first-parent', '--format=', '-G', '^version:', '-U0', '--', 'app/pubspec.yaml');
  const history = new Map();
  for (const [, version, code] of versions.matchAll(/^\+version: (\d+\.\d+\.\d+)\+(\d+)$/gm)) {
    if (!history.has(Number(code))) history.set(Number(code), `${version} (${code})`);
  }
  return history;
}

function assertMain() {
  // A temporary detached worktree is safe only at the exact origin/main commit.
  const branch = git('branch', '--show-current');
  if ((branch && branch !== 'main') || git('status', '--porcelain')) throw Error('Use a clean main checkout');
  for (const kind of [[], ['--push']]) {
    const url = git('remote', 'get-url', ...kind, 'origin');
    if (!/^(?:https:\/\/github\.com\/|git@github\.com:)Niek\/doorbell-companion(?:\.git)?$/i.test(url)) throw Error('Unexpected origin');
  }
  return git('rev-parse', 'HEAD');
}

function guard(commit) {
  if (assertMain() !== commit || git('rev-parse', 'origin/main') !== commit ||
      git('ls-remote', 'origin', 'refs/heads/main').split(/\s/)[0] !== commit) {
    throw Error('main changed. Check Git and store state before continuing.');
  }
}

export function checkRelay(env) {
  if (env.RELAY_BASE_URL || env.ORG_GRADLE_PROJECT_RELAY_BASE_URL || env.ORG_GRADLE_PROJECT_relayBaseUrl) {
    throw Error('Unset the relay URL override before releasing Doorbell Companion');
  }
}

function checks(opts) {
  run(process.execPath, '../tool/translate.mjs', '--check');
  if (opts.android) {
    for (const file of ['key.properties','upload-keystore.jks']) {
      if (!statSync(join(dir, 'android', file)).size) throw Error(`Empty ${file}`);
    }
  }
  buildEnv = prepareTools(root, opts);
  run('flutter', 'pub', 'get', '--enforce-lockfile');
  run('flutter', 'analyze');
  run('flutter', 'test', '--no-pub');
  const temp = mkdtempSync(join(tmpdir(), 'doorbell-motion-'));
  try {
    const binary = join(temp, 'motion-test');
    run('cc', '-std=c11', '-Wall', '-Wextra', '-Werror', 'motion/MotionTrackerTest.c', '-lm', '-o', binary);
    run(binary);
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}

function bump(text, target, opts) {
  const updated = text.replace(versionLine, `version: ${target.version}+${target.build}`);
  writeFileSync(pubspec, updated);
  try {
    checks(opts);
    if (readFileSync(pubspec, 'utf8') !== updated || git('status', '--porcelain') !== 'M app/pubspec.yaml') {
      throw Error('Unexpected changes during release checks');
    }
    git('commit', '-m', subject(target), '--', 'app/pubspec.yaml');
  } catch (e) {
    if (readFileSync(pubspec, 'utf8') === updated) writeFileSync(pubspec, text);
    throw e;
  }
  git('push', 'origin', 'HEAD:refs/heads/main');
  return git('rev-parse', 'HEAD');
}

function buildIos(key, target, check, declaration) {
  const auth = ['-allowProvisioningUpdates', '-authenticationKeyPath', key.path,
    '-authenticationKeyID', key.keyId, '-authenticationKeyIssuerID', key.issuer];
  run('flutter', 'build', 'ios', '--release', '--config-only', '--no-codesign', '--no-pub');
  withExportConfig(declaration, file => {
    run('xcodebuild', '-quiet', 'archive', '-workspace', 'ios/Runner.xcworkspace', '-scheme', 'Runner',
      '-configuration', 'Release', '-destination', 'generic/platform=iOS', '-archivePath', archive,
      '-xcconfig', file, ...auth, 'DEVELOPMENT_TEAM=' + app.team, 'CODE_SIGN_STYLE=Automatic');
  });
  verifyArchive(archive, app, target, declaration);
  check();
  run('xcodebuild', '-exportArchive', '-archivePath', archive, '-exportPath', join(dir, 'build/ios/testflight'),
    '-exportOptionsPlist', 'ios/TestFlightExportOptions.plist', ...auth);
}

async function report(target, play, apple, sha, waitForGithub = false) {
  let ok = true;
  if (play) {
    try {
      const rows = play.status(target);
      console.log('Google Play', rows);
      ok = rows.every(row => row.rollout === 'completed' && (row.lifecycle === 'RELEASE_LIFECYCLE_STATE_PUBLISHED' ||
        row.track === 'beta' && row.lifecycle === 'RELEASE_LIFECYCLE_STATE_IN_REVIEW'));
    } catch (error) {
      console.error('Google Play', error.message);
      ok = false;
    }
    try {
      console.log('GitHub Release', await github.downloadUrl(target, sha, waitForGithub && sleep));
    } catch (error) {
      console.error('GitHub Release', error.message);
      ok = false;
    }
  }
  if (apple) {
    try {
      const result = await apple.status(target, await apple.groups());
      console.log('TestFlight', result);
      ok = ok && result.state === 'VALID' && result.internal && result.external && result.notes &&
        result.autoNotifyEnabled && result.encryption === true && result.declarationLinked &&
        app.internalStates.includes(result.internalBuildState) &&
        ['WAITING_FOR_BETA_REVIEW', 'IN_BETA_REVIEW', 'BETA_APPROVED', 'IN_BETA_TESTING'].includes(result.externalBuildState);
    } catch (error) {
      console.error('TestFlight', error.message);
      ok = false;
    }
  }
  try {
    console.log('Hosted CI for', sha, execFileSync('gh', ['run', 'list', '--repo', app.repo, '--commit', sha,
      '--json', 'status,conclusion,name,headBranch,url'], { encoding: 'utf8', stdio: 'pipe' }).trim());
  } catch { console.warn('Check hosted CI for ' + sha); }
  if (!ok) throw Error('Some destinations are incomplete or unverified. Check the report before resuming.');
}

async function main(opts) {
  if (opts.help) return console.log(usage);
  if (opts.mode === 'prepare-tools') return prepareTools(root, opts);
  const patch = opts.mode === 'patch';
  const write = !opts.dry && (patch || opts.mode === 'resume');
  if (opts.android && (patch || opts.mode === 'resume')) checkRelay(process.env);
  let commit = git('rev-parse', 'HEAD');
  if (write) {
    assertMain();
    if (git('branch', '--show-current')) git('pull', '--ff-only', 'origin', 'main');
    guard(commit);
  }
  const text = readFileSync(pubspec, 'utf8');
  const current = parseVersion(text);
  console.log(app.name, current, 'HEAD', commit);
  if (opts.mode === 'verify-artifacts') {
    if (opts.android) verifyBundle(aab, app, current);
    if (opts.ios) verifyArchive(archive, app, current);
    return console.log('Selected artifacts verified');
  }
  const play = opts.android || patch ? playStore(app) : null;
  const key = opts.ios || patch ? appleKey(join(homedir(), '.config/doorbell-companion/testflight')) : null;
  const apple = key && testFlight(app, appleRequest(key));
  const bumpCommit = git('log', '-1', '-G', '^version:', '--format=%H', '--', 'app/pubspec.yaml');
  if (opts.mode === 'status') return report(current, play, apple, bumpCommit);

  const groups = opts.ios && await apple.groups();
  let target = current;
  const next = play?.nextCode();
  if (patch) {
    const changes = git('log', '--no-merges', '--format=- %s', bumpCommit + '..HEAD');
    console.log('Changes since the last version commit\n' + (changes || '(none)'));
    const version = nextPatch(current, next, 0).version;
    const { highest } = await apple.inventory(version);
    target = nextPatch(current, next, highest);
  } else {
    if (git('log', '-1', '--format=%s', bumpCommit) !== subject(current)) throw Error('Expected a release commit');
  }
  const ios = opts.ios ? await apple.inspect(target) : null;
  const declaration = ios ? await apple.declaration() : null;
  const tag = opts.android ? github.plan(target, patch ? null : bumpCommit) : null;
  console.log('Release plan', {
    target, github: tag, ios: ios?.state, encryption: declaration?.state, workflow: workflowVersions(root),
  });
  const android = opts.android ? play.plan(play.tracks(), target, next, playHistory()) : null;
  if (android) {
    console.log('Google Play', android);
    if (!android.promote && android.beta !== target.build) {
      console.log('Preserving Open testing review for build', android.beta, '— resume after publication.');
    }
  }
  if (ios && !['ABSENT','PROCESSING','VALID'].includes(ios.state)) throw Error('Review failed Apple upload before proceeding');
  if (opts.dry) return;
  if (ios) {
    requireApproval(declaration);
    if (ios.encryption === false) throw Error('This build declares exempt encryption. Check App Store Connect.');
  }
  if (patch && !opts.notes && process.stdin.isTTY) {
    const prompt = createInterface({ input: process.stdin, output: process.stdout });
    try { opts.notes = (await prompt.question('English (UK) release notes: ')).trim(); }
    finally { prompt.close(); }
  }
  const needsBuild = android?.upload || ios?.state === 'ABSENT';
  if (!patch && needsBuild && bumpCommit !== commit) {
    throw Error('A new upload requires the original version commit. Check --status first.');
  }
  if ((patch || needsBuild) && !opts.notes) throw Error('Supply --notes before releasing');
  if (opts.notes?.length > 500) throw Error('Keep release notes within 500 characters');
  if (patch) commit = bump(text, target, opts);
  else if (needsBuild) checks(opts);
  const check = () => guard(commit);
  check();
  const releaseCommit = patch ? commit : bumpCommit;
  console.log('Releasing', target, 'from', releaseCommit);
  if (android) {
    if (android.upload) {
      run('flutter', 'build', 'appbundle', '--release', '--no-pub');
      verifyBundle(aab, app, target, buildEnv);
    }
    play.publish(target, android, android.upload ? aab : null, opts.notes, check);
  }
  if (ios) {
    if (ios.state === 'ABSENT' && (await apple.inspect(target)).state === 'ABSENT') buildIos(key, target, check, declaration);
    check();
    await apple.distribute(target, groups, opts.test || opts.notes);
  }
  let pushedTag = false;
  if (android) {
    try { pushedTag = await github.publish(target, releaseCommit, opts.notes, play, check); }
    catch (error) {
      console.error('GitHub Release:', error.message);
      process.exitCode = 1;
    }
  }
  await report(target, opts.android && play, opts.ios && apple, releaseCommit, pushedTag);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    await main(options(process.argv.slice(2)));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
