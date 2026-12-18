import { execFileSync } from 'node:child_process';
import { setTimeout as sleep } from 'node:timers/promises';

function gplay(args) {
  try {
    return execFileSync('gplay', args, { encoding: 'utf8', stdio: 'pipe' }).trim();
  } catch (error) {
    throw Error(String(error.stderr || error.message).split('\n')[0]);
  }
}

export function playStore(app, run = gplay) {
  const account = ['--account', app.publisher];
  const call = (...args) => run([...args, ...account, '--package', app.pkg]);
  const json = (...args) => JSON.parse(call(...args, '--output', 'json'));
  const tracks = () => json('tracks', 'list').tracks;
  const releases = (list, track) => list.find(t => t.track === track)?.releases ?? [];

  async function downloadApk(target, dest, wait = sleep) {
    const version = ['--version-code', String(target.build)];
    for (const delay of [0, 10000, 20000, 30000]) {
      if (delay) await wait(delay);
      const { generatedApks = [] } = json('releases', 'generated', 'list', ...version);
      if (generatedApks.length > 1) throw Error('Multiple Play signing keys. Review the APK signing certificate.');
      const id = generatedApks[0]?.generatedUniversalApk?.downloadId;
      if (id) return call('releases', 'generated', 'download', id, ...version, '--dest', dest);
    }
    throw Error('Play has not generated a universal APK yet. Check Play before resuming.');
  }

  function nextCode() {
    run(['auth', 'status', ...account]);
    const next = Number(call('releases', 'version-code', 'next'));
    if (!Number.isSafeInteger(next) || next < 1) throw Error('Invalid Play version code');
    return next;
  }

  function plan(list, target) {
    const current = track => {
      const rows = releases(list, track);
      if (!rows.length) return false;
      const [row] = rows;
      const codes = row?.versionCodes;
      if (rows.length !== 1 || row?.status !== 'completed' || codes?.length !== 1 ||
          ![target.build, target.previous].includes(Number(codes[0]))) {
        const actual = rows.map(r => `${r.versionCodes?.join(',')} (${r.status})`).join(', ');
        throw Error(`Unexpected ${track} release: ${actual}. Expected completed build ${target.previous} or ${target.build}. Check Play Console before replacing it.`);
      }
      return Number(codes[0]) === target.build;
    };
    const internal = current('internal');
    const beta = current('beta');
    if (beta && !internal) throw Error('Open testing is ahead of Internal');
    return { upload: !internal, promote: !beta };
  }

  function publish(target, file, notes, guard) {
    const before = tracks();
    const steps = plan(before, target);
    if (steps.upload) {
      if (!file || !notes) throw Error('Need a verified AAB and release notes');
      const upload = ['releases', 'upload', file, '--track', 'internal', '--complete',
        '--strict-preflight', '--changes-in-review', 'error',
        '--release-name', `${target.version} (${target.build})`, '--release-notes', notes];
      call(...upload, '--dry-run');
      guard();
      call(...upload);
    }
    if (steps.promote) {
      const promote = ['releases', 'promote', '--from', 'internal', '--to', 'beta',
        '--version-code', String(target.build), '--complete', '--changes-in-review', 'error'];
      const preview = json(...promote, '--plan');
      const state = plan([
        { track: 'internal', releases: [preview.source] },
        { track: 'beta', releases: preview.replaced ?? [] },
      ], target);
      if (!preview.plan || preview.from !== 'internal' || preview.to !== 'beta' ||
          preview.status !== 'completed' || state.upload || !state.promote ||
          (preview.replaced ?? []).length !== releases(before, 'beta').length) {
        throw Error('Unexpected Open testing promotion plan');
      }
      console.log(`Promoting ${target.build} from Internal to Open testing`);
      guard();
      call(...promote);
    }
  }

  function status(target) {
    const list = tracks();
    return ['internal', 'beta'].map(track => {
      const rows = releases(list, track);
      const exact = rows.find(r => r.versionCodes?.some(n => Number(n) === target.build));
      const row = { track, codes: rows.flatMap(r => r.versionCodes), rollout: exact?.status ?? 'absent' };
      if (!exact) return row;
      try {
        const result = json('releases', 'lifecycle', 'list', '--track', track);
        const active = result.releases?.find(r => r.activeArtifacts?.some(a => Number(a.versionCode) === target.build));
        row.lifecycle = active?.releaseLifecycleState;
      } catch (e) {
        row.warning = e.message;
      }
      if (!row.lifecycle || !['RELEASE_LIFECYCLE_STATE_PUBLISHED', 'RELEASE_LIFECYCLE_STATE_IN_REVIEW'].includes(row.lifecycle)) {
        row.check = app.console[track];
      }
      return row;
    });
  }
  return { nextCode, tracks, plan, publish, status, downloadApk };
}
