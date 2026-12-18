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

  function lifecycle(track, code) {
    const result = json('releases', 'lifecycle', 'list', '--track', track);
    const matches = result.releases?.filter(r => r.activeArtifacts?.some(a => Number(a.versionCode) === code));
    return matches?.length === 1 ? matches[0].releaseLifecycleState : undefined;
  }

  function completedCode(rows, track) {
    if (!rows.length) return null;
    const [row] = rows;
    const code = Number(row?.versionCodes?.[0]);
    if (rows.length !== 1 || row?.status !== 'completed' || row.versionCodes?.length !== 1 ||
        !Number.isSafeInteger(code) || code <= 0) {
      throw Error(`Unexpected ${track} release. Expected one completed build. Check Play Console.`);
    }
    return code;
  }

  function snapshot(list) {
    for (const track of ['internal', 'beta']) {
      if (list.filter(row => row.track === track).length !== 1) throw Error(`Missing or ambiguous Play track: ${track}`);
    }
    return {
      internal: completedCode(releases(list, 'internal'), 'internal'),
      beta: completedCode(releases(list, 'beta'), 'beta'),
    };
  }

  // A shared pubspec bump can be iOS-only. Check the latest Play upload
  // and match both track releases against this app's version history.
  function plan(list, target, next, history) {
    const { internal, beta } = snapshot(list);
    if ((internal ?? 0) !== next - 1) {
      throw Error(`Unexpected Internal build ${internal}. Play's highest code is ${next - 1}. Check Play Console.`);
    }
    if (internal > target.build || (beta !== null && beta > internal)) throw Error('Unexpected newer Play release');
    for (const [track, code] of Object.entries({ internal, beta })) {
      if (code === null) continue;
      const name = releases(list, track)[0].name;
      const expected = code === target.build ? `${target.version} (${code})` : history.get(code);
      if (!expected || name !== expected) throw Error(`Unexpected ${track} release ${name} (code ${code}). Check Play Console.`);
    }
    const betaState = beta === null ? null : lifecycle('beta', beta);
    if (beta !== null && !['RELEASE_LIFECYCLE_STATE_PUBLISHED', 'RELEASE_LIFECYCLE_STATE_IN_REVIEW'].includes(betaState)) {
      throw Error(`Open testing build ${beta} is ${betaState || 'unverified'}. Check Play Console before releasing.`);
    }
    const preserve = beta !== target.build && betaState === 'RELEASE_LIFECYCLE_STATE_IN_REVIEW';
    return { internal, beta, betaState, upload: internal !== target.build, promote: beta !== target.build && !preserve };
  }

  function publish(target, steps, file, notes, guard) {
    const before = snapshot(tracks());
    if (before.internal !== steps.internal || before.beta !== steps.beta) {
      throw Error('Play tracks changed after preview. Check Play Console before resuming.');
    }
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
      if (!preview.plan || preview.from !== 'internal' || preview.to !== 'beta' ||
          preview.status !== 'completed' || completedCode([preview.source], 'internal') !== target.build ||
          completedCode(preview.replaced ?? [], 'beta') !== steps.beta) {
        throw Error('Unexpected Open testing promotion plan');
      }
      if (steps.beta !== null && lifecycle('beta', steps.beta) !== 'RELEASE_LIFECYCLE_STATE_PUBLISHED') {
        throw Error('Open testing review state changed. Check Play Console before resuming.');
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
      // Show the actual track's lifecycle even when the requested build is absent.
      const code = exact ? target.build : row.codes.length === 1 ? Number(row.codes[0]) : null;
      if (!code) return row;
      try {
        row.lifecycle = lifecycle(track, code);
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
