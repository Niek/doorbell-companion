import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { sync } from './translate.mjs';
import { nativeResources, validateMessage } from './translation-resources.mjs';

function fixture(t) {
  const app = mkdtempSync(join(tmpdir(), 'doorbell-l10n-'));
  t.after(() => rmSync(app, { recursive: true, force: true }));
  const dir = join(app, 'lib/l10n');
  mkdirSync(dir, { recursive: true });
  const path = lang => join(dir, `app_${lang}.arb`);
  const read = lang => JSON.parse(readFileSync(path(lang), 'utf8'));
  const save = (lang, messages) => writeFileSync(path(lang), JSON.stringify(messages, null, 2) + '\n');
  save('en', { '@@locale': 'en', viewLive: 'View live', nativeMute: 'Mute', '@nativeMute': { description: 'Button' } });
  const calls = [];
  const translate = (lang, messages) => {
    calls.push([lang, Object.keys(messages)]);
    return Object.fromEntries(Object.entries(messages).map(([key, { text }]) => [key, lang + ' ' + text]));
  };
  return { app, calls, read, save, run: options => sync({ app, translate, ...options }) };
}

test('adding a language and changing one message translates only what is needed', async t => {
  const { run, read, save, calls } = fixture(t);
  await run({ add: ['nl'] });
  await run({ add: ['de'] });
  await run({ check: true });
  await run();
  assert.deepEqual(calls, [['nl', ['viewLive', 'nativeMute']], ['de', ['viewLive', 'nativeMute']]]);
  save('en', { ...read('en'), viewLive: 'View camera', newText: 'Added' });
  await assert.rejects(run({ check: true }), /outdated/);
  assert.equal(calls.length, 2);
  assert.equal(read('nl').viewLive, 'nl View live');
  await run();
  assert.deepEqual(calls.slice(2), [['de', ['viewLive', 'newText']], ['nl', ['viewLive', 'newText']]]);
  await run({ check: true });
});

test('only changed English wording prompts a review of manual edits', async t => {
  const { run, read, save, calls } = fixture(t);
  await run({ add: ['nl'] });
  save('nl', { ...read('nl'), nativeMute: 'Dempen' });
  await assert.rejects(run({ check: true }), /strings.xml/);
  await run();
  save('en', { ...read('en'), '@nativeMute': { description: 'Mute the microphone' } });
  await run({ check: true });
  await assert.rejects(run({ keep: ['nl:nativeMute'] }), /No matching/);
  save('en', { ...read('en'), nativeMute: 'Mute microphone' });
  await assert.rejects(run(), /nl:nativeMute/);
  await run({ keep: ['nl:nativeMute'] });
  await run({ check: true });
  assert.equal(read('nl').nativeMute, 'Dempen');
  assert.equal(calls.length, 1);
});

test('unknown keys and manually edited translations cannot be silently deleted', async t => {
  const { run, read, save, calls } = fixture(t);
  await run({ add: ['nl'] });
  const nl = read('nl');
  save('nl', { ...nl, typo: 'Behouden' });
  await assert.rejects(run(), /nl:typo/);
  assert.equal(read('nl').typo, 'Behouden');
  const en = read('en');
  delete en.viewLive;
  save('en', en);
  save('nl', { ...nl, viewLive: 'Live kijken' });
  await assert.rejects(run(), /nl:viewLive/);
  save('nl', nl);
  await run();
  assert.equal(read('nl').viewLive, undefined);
  assert.equal(calls.length, 1);
});

test('a malformed batch or API failure leaves every language untouched', async t => {
  const { run, read, save } = fixture(t);
  await run({ add: ['de', 'nl'] });
  save('en', { ...read('en'), viewLive: 'Watch {name}' });
  await assert.rejects(run({ translate: () => ({ viewLive: 'See {other}' }) }), /placeholders/);
  await assert.rejects(run({ translate: () => ({ viewLive: 'See {name}', extra: 'unexpected' }) }), /count/);
  await assert.rejects(run({ translate: lang => {
    if (lang === 'nl') throw Error('unavailable');
    return { viewLive: 'See {name}' };
  } }), /unavailable/);
  assert.equal(read('de').viewLive, 'de View live');
  await assert.rejects(run({ check: true }), /outdated/);
  await assert.rejects(run({ add: ['../'] }), /two-letter/);
});

test('native catalogues preserve argument order, percent signs, quotes and platform boundaries', () => {
  const en = {
    viewLive: 'View', nativeResult: '{name}: {result}', androidOnly: 'Android',
    androidPercent: '50% today, 100% tomorrow', iosOnly: 'iOS', iosNSCameraUsageDescription: 'Camera permission',
  };
  const fr = { ...en, nativeResult: '100% {result} & "{name}" <ici>', androidOnly: "L'appel" };
  const files = nativeResources({ en, fr });
  const xml = files['android/app/src/main/res/values-fr/strings.xml'];
  assert.ok(xml.includes('100%% %2$s &amp; \\"%1$s\\" &lt;ici&gt;'));
  assert.ok(xml.includes("L\\'appel"));
  assert.ok(xml.includes('name="androidPercent" formatted="false">50% today, 100% tomorrow</string>'));
  assert.doesNotMatch(xml, /iosOnly|viewLive/);
  const local = JSON.parse(files['ios/Runner/Localizable.xcstrings']).strings;
  assert.deepEqual(Object.keys(local), ['nativeResult', 'iosOnly']);
  assert.equal(local.nativeResult.localizations.fr.stringUnit.value, '100%% %2$@ & "%1$@" <ici>');
  const info = JSON.parse(files['ios/Runner/InfoPlist.xcstrings']).strings;
  assert.deepEqual(Object.keys(info), ['NSCameraUsageDescription']);
  assert.throws(() => validateMessage('test', '{name}', '{name} {name}'), /placeholders/);
  assert.throws(() => validateMessage('test', 'Open Home Assistant', 'Open app'), /Home Assistant/);
  assert.throws(() => validateMessage('test', '{name}', '{name'), /simple/);
});

test('Swift lookups match bundled keys and their argument counts', () => {
  // Unlike R.string and generated Dart getters, a misspelled Swift string still compiles.
  const runner = new URL('../app/ios/Runner/', import.meta.url);
  const read = file => readFileSync(new URL(file, runner), 'utf8');
  const { strings } = JSON.parse(read('Localizable.xcstrings'));
  const en = JSON.parse(read('../../lib/l10n/app_en.arb'));
  for (const file of readdirSync(runner).filter(name => name.endsWith('.swift'))) {
    const source = read(file);
    // Arguments are identifiers, property accesses or a simple conversion like String(status).
    const calls = [...source.matchAll(/\blocalized\("(\w+)"((?:[^()]|\([^()]*\))*)\)/g)];
    assert.equal(calls.length, source.match(/\blocalized\("/g)?.length ?? 0, file);
    for (const [, key, args] of calls) {
      assert.ok(Object.hasOwn(strings, key), `${file}: ${key}`);
      const placeholders = new Set(en[key].match(/\{\w+\}/g));
      assert.equal(args.split(',').length - 1, placeholders.size, `${file}: ${key}`);
    }
  }
});

test('iOS permission fallback text matches the English catalogue', () => {
  const runner = new URL('../app/ios/Runner/', import.meta.url);
  const plist = readFileSync(new URL('Info.plist', runner), 'utf8');
  const { strings } = JSON.parse(readFileSync(new URL('InfoPlist.xcstrings', runner), 'utf8'));
  for (const [key, { localizations }] of Object.entries(strings)) {
    const fallback = new RegExp(`<key>${key}</key>\\s*<string>(.*?)</string>`).exec(plist);
    assert.equal(fallback?.[1], localizations.en.stringUnit.value.replaceAll('&', '&amp;').replaceAll('<', '&lt;'), key);
  }
});
