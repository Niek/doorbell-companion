import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';

export function workflowVersions(repo) {
  const workflow = readFileSync(join(repo, '.github/workflows/android-apk.yml'), 'utf8');
  const flutter = workflow.match(/^\s*flutter-version:\s*['"]?(\d+\.\d+\.\d+)['"]?\s*$/m)?.[1];
  const java = workflow.match(/^\s*java-version:\s*['"]?(\d+)['"]?\s*$/m)?.[1];
  if (!flutter || !java) throw Error('Expected pinned Flutter and Java versions in android-apk.yml');
  return { flutter, java };
}

const read = (cmd, args) => execFileSync(cmd, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const run = (cmd, args) => execFileSync(cmd, args, { stdio: 'inherit' });

// Only publish a cache entry when installation and version checks have succeeded.
function install(cache, name, prepare) {
  const target = join(cache, name);
  if (!existsSync(target)) {
    mkdirSync(cache, { recursive: true, mode: 0o700 });
    const temp = mkdtempSync(join(cache, '.install-'));
    try {
      const sdk = join(temp, 'sdk');
      prepare(sdk, temp);
      renameSync(sdk, target);
    } finally {
      rmSync(temp, { recursive: true, force: true });
    }
  }
  return target;
}

function javaVersion(home) {
  if (!home || !existsSync(join(home, 'release'))) return null;
  return readFileSync(join(home, 'release'), 'utf8').match(/^JAVA_VERSION="(\d+)/m)?.[1];
}

function javaHome(cache, major) {
  if (javaVersion(process.env.JAVA_HOME) === major) return process.env.JAVA_HOME;
  try {
    const home = read('/usr/libexec/java_home', ['-F', '-v', major]);
    if (javaVersion(home) === major) return home;
  } catch { /* No matching system JDK. */ }
  const arch = process.arch === 'arm64' ? 'aarch64' : 'x64';
  const root = install(cache, `temurin-${major}-${arch}`, (sdk, temp) => {
    const url = `https://api.adoptium.net/v3/assets/latest/${major}/hotspot?architecture=${arch}&os=mac&image_type=jdk&vendor=eclipse`;
    const [{ binary: { package: pkg } }] = JSON.parse(read('curl', ['-fsS', '--retry', '2', url]));
    if (!pkg.link.startsWith(`https://github.com/adoptium/temurin${major}-binaries/`)) throw Error('Unexpected JDK source');
    const archive = join(temp, 'jdk.tar.gz');
    run('curl', ['-fsSL', '--proto', '=https', '--retry', '2', '-o', archive, pkg.link]);
    if (read('shasum', ['-a', '256', archive]).split(' ')[0] !== pkg.checksum) throw Error('JDK checksum mismatch');
    mkdirSync(sdk);
    run('tar', ['-xzf', archive, '-C', sdk, '--strip-components=1']);
    if (javaVersion(join(sdk, 'Contents/Home')) !== major) throw Error('Unexpected JDK version');
  });
  const home = join(root, 'Contents/Home');
  if (javaVersion(home) !== major) throw Error(`Invalid cached JDK at ${home}`);
  return home;
}

function flutterRoot(cache, version) {
  const source = 'https://github.com/flutter/flutter.git';
  let local;
  try {
    const candidate = resolve(dirname(realpathSync(read('which', ['flutter']))), '..');
    if (read('git', ['-C', candidate, 'remote', 'get-url', 'origin']) === source) local = candidate;
    if (local && read('git', ['-C', local, 'describe', '--tags', '--exact-match']) === version) return local;
  } catch { /* Use a cached checkout of the exact tag. */ }
  return install(cache, `flutter-${version}-${process.arch}`, (sdk) => {
    if (local) {
      try { read('git', ['-C', local, 'rev-parse', '--verify', 'refs/tags/' + version]); }
      catch { local = null; }
    }
    run('git', ['clone', '--quiet', '--single-branch', '--branch', version,
      ...(local ? ['--no-hardlinks', local] : ['--depth', '1', source]), sdk]);
    if (local) run('git', ['-C', sdk, 'remote', 'set-url', 'origin', source]);
  });
}

export function prepareTools(repo, { android, ios }) {
  const versions = workflowVersions(repo);
  const cache = join(homedir(), 'Library/Caches/companion-release');
  const root = flutterRoot(cache, versions.flutter);
  const java = android ? javaHome(cache, versions.java) : null;
  const env = {
    ...process.env,
    PATH: [join(root, 'bin'), ...(java ? [join(java, 'bin')] : []), process.env.PATH].join(':'),
    XDG_CONFIG_HOME: join(cache, 'config-' + versions.java),
    ...(java && { JAVA_HOME: java }),
  };
  const flutter = (...args) => execFileSync('flutter', args, { env, encoding: 'utf8' });
  // The first invocation can prepend Dart SDK download progress to stdout.
  const actual = flutter('--version').match(/^Flutter (\S+)/m)?.[1];
  if (actual !== versions.flutter) throw Error(`Flutter mismatch at ${root}`);
  console.log(`Flutter ${versions.flutter}  ${root}`);
  if (java) {
    console.log(`JDK ${versions.java}  ${java}`);
    // Legacy settings take precedence over XDG_CONFIG_HOME. Never edit them.
    if (!existsSync(join(homedir(), '.flutter_settings'))) flutter('config', '--jdk-dir=' + java);
    const configured = flutter('config', '--list').match(/^[ \t]*jdk-dir:[ \t]*(.+)$/m)?.[1];
    if (javaVersion(configured) !== versions.java) throw Error('Check legacy Flutter jdk-dir settings');
  }
  execFileSync('flutter', ['precache', ...(android ? ['--android'] : []), ...(ios ? ['--ios'] : [])],
    { env, stdio: 'inherit' });
  return env;
}
