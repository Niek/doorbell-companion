import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export function githubReleases(app, runGit, release) {
  const apkName = app.name.replaceAll(' ', '-') + '.apk';
  release ??= (...args) => {
    return execFileSync('gh', ['release', ...args, '--repo', app.repo], { encoding: 'utf8', stdio: 'pipe' }).trim();
  };

  function plan(target, commit) {
    const tag = `v${target.version}`;
    const ref = `refs/tags/${tag}`;
    const remote = runGit('ls-remote', '--refs', 'origin', ref);
    if (remote && remote !== `${commit}\t${ref}`) throw Error(`Unexpected existing tag ${tag}. Check GitHub before releasing.`);
    return { tag, push: !remote };
  }

  function view(tag) {
    try { return JSON.parse(release('view', tag, '--json', 'isDraft,targetCommitish,assets')); }
    catch (error) {
      if (error.stderr?.trim() !== 'release not found') throw error;
      return null;
    }
  }

  async function publish(target, commit, notes, play, check) {
    const { tag, push } = plan(target, commit);
    const existing = view(tag);
    if (existing && !existing.isDraft) {
      if (push) throw Error('Published release is missing its tag');
      return false;
    }
    if (existing && (existing.targetCommitish !== commit || existing.assets.some(a => a.name !== apkName || a.state !== 'uploaded'))) {
      throw Error(`Check the existing GitHub release for ${tag} before resuming`);
    }
    if (!existing?.assets.length) {
      const temp = mkdtempSync(join(tmpdir(), 'companion-apk-'));
      try {
        const apk = join(temp, apkName);
        await play.downloadApk(target, apk);
        check();
        if (existing) release('upload', tag, apk);
        else release('create', tag, apk, '--draft', '--target', commit, '--title', `${app.name} ${tag}`,
          ...(notes ? ['--notes', notes] : ['--generate-notes']));
      } finally {
        rmSync(temp, { recursive: true, force: true });
      }
    }
    if (push) {
      check();
      runGit('push', '--no-follow-tags', 'origin', `${commit}:refs/tags/${tag}`);
    } else console.log('Tag already exists. Check the original GitHub Release workflow for', tag);
    return push;
  }

  async function downloadUrl(target, commit, wait) {
    const { tag, push } = plan(target, commit);
    if (push) throw Error(`Missing tag ${tag}`);
    let result = view(tag);
    for (let i = 0; wait && result?.isDraft && i < 6; i++) {
      await wait(10000);
      result = view(tag);
    }
    if (result?.isDraft) throw Error(`${tag} is still a draft. Check the GitHub Release workflow.`);
    const apk = result?.assets.find(a => a.name === apkName && a.state === 'uploaded');
    if (!apk?.url) throw Error(`Missing published APK for ${tag}`);
    return apk.url;
  }

  return { plan, publish, downloadUrl };
}
