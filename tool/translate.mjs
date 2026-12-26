#!/usr/bin/env node
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { nativeResources, validateMessage } from './translation-resources.mjs';

const root = fileURLToPath(new URL('../app/', import.meta.url));
const dir = 'lib/l10n';
const arb = lang => `${dir}/app_${lang}.arb`;
const lock = `${dir}/translations.lock.json`;
const digest = value => createHash('sha256').update(value).digest('hex').slice(0, 16);
const json = value => JSON.stringify(value, null, 2) + '\n';
const languages = new Intl.DisplayNames('en', { type: 'language', fallback: 'none' });

export async function gemini(lang, messages) {
  const apiKey = process.env.GEMINI_API_KEY;
  if (!apiKey) throw Error('Set GEMINI_API_KEY to translate new or changed messages.');
  const model = process.env.GEMINI_MODEL || 'gemini-3.1-flash-lite';
  const language = languages.of(lang);
  const prompt = `Translate these Doorbell Companion mobile UI messages from English to ${language} (${lang}).
Use natural, concise, consistent wording. This app connects to Home Assistant and rings a phone
with live video when a visitor presses a doorbell. Answer/decline refer to a call. Mute controls
the phone microphone. Keep buttons short, especially View live, Test ring, Join call and Unmute.
Keep Home Assistant, Doorbell Companion, Mobile App, WebRTC, Firebase, identifiers, URLs,
symbols and every {placeholder} unchanged. Keep meaning and punctuation. Never translate keys.
Return only the translated text per key. Descriptions provide context and must not be included.
${JSON.stringify(messages)}`;
  const required = Object.keys(messages);
  const properties = Object.fromEntries(required.map(key => [key, { type: 'string' }]));
  const body = JSON.stringify({
    contents: [{ parts: [{ text: prompt }] }],
    generationConfig: {
      responseMimeType: 'application/json',
      responseJsonSchema: { type: 'object', properties, required },
    },
  });
  for (let attempt = 0; ; attempt++) {
    const response = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent`, {
      method: 'POST', headers: { 'Content-Type': 'application/json', 'x-goog-api-key': apiKey },
      body, signal: AbortSignal.timeout(90000), redirect: 'error',
    });
    if (response.ok) {
      const result = await response.json();
      const text = result.candidates?.[0]?.content?.parts?.at(-1)?.text;
      if (!text) throw Error(`${lang}: Gemini returned no translation`);
      return JSON.parse(text);
    }
    if (attempt === 2 || ![429, 500, 502, 503, 504].includes(response.status)) {
      throw Error(`${lang}: Gemini returned HTTP ${response.status} for ${model}`);
    }
    await sleep(response.status === 429 ? 30000 : 2000 * (attempt + 1));
  }
}

export async function sync({ app = root, check = false, add = [], keep = [], translate = gemini } = {}) {
  const read = path => existsSync(join(app, path)) ? readFileSync(join(app, path), 'utf8') : '';
  const en = JSON.parse(read(arb('en')));
  const keys = Object.keys(en).filter(key => !key.startsWith('@'));
  if (en['@@locale'] !== 'en' || !keys.length) throw Error('Expected English messages in app_en.arb');
  const previous = JSON.parse(read(lock) || '{}');
  const current = {};
  for (const key of keys) {
    if (!/^[a-z][a-zA-Z0-9]*$/.test(key)) throw Error(`Invalid key: ${key}`);
    validateMessage(key, en[key], en[key]);
    current[key] = { en: digest(en[key]) };
  }

  const targets = new Set(readdirSync(join(app, dir)).filter(f => f.endsWith('.arb'))
    .map(f => f.slice(4, -4)));
  targets.delete('en');
  for (const lang of add) targets.add(lang);
  const bundles = { en };
  const pending = new Map();
  const conflicts = [];
  const unused = new Set(keep);
  for (const lang of [...targets].sort()) {
    if (!/^[a-z]{2}$/.test(lang) || lang === 'en' || !languages.of(lang)) {
      throw Error(`Expected a two-letter target language: ${lang}`);
    }
    const old = JSON.parse(read(arb(lang)) || '{}');
    if (old['@@locale'] && old['@@locale'] !== lang) throw Error(`Wrong locale in ${arb(lang)}`);
    // Only prune removed messages if the translation is still machine-generated.
    for (const key of Object.keys(old)) {
      if (key === '@@locale' || Object.hasOwn(current, key)) continue;
      if (typeof old[key] !== 'string' || digest(old[key]) !== previous[key]?.[lang]) {
        throw Error(`Unknown or manually edited key ${lang}:${key}. Review it before removing it.`);
      }
    }
    const bundle = bundles[lang] = { '@@locale': lang };
    const todo = [];
    for (const key of keys) {
      // Keep the last machine translation's digest so we can recognise subsequent human edits.
      const baseline = previous[key]?.[lang];
      const changed = current[key].en !== previous[key]?.en;
      const edited = old[key] !== undefined && digest(old[key]) !== baseline;
      if (changed && edited && !unused.delete(`${lang}:${key}`)) {
        conflicts.push(`${lang}:${key}`);
        continue;
      }
      if (old[key] === undefined || (changed && !edited)) {
        todo.push(key);
      } else {
        validateMessage(`${lang}:${key}`, en[key], old[key]);
        bundle[key] = old[key];
        current[key][lang] = baseline ?? 'manual';
      }
    }
    if (todo.length) pending.set(lang, todo);
  }
  if (conflicts.length) throw Error('English changed under manual edits. Review and pass --keep LANG:KEY or remove the translation to regenerate: ' + conflicts.join(', '));
  if (unused.size) throw Error('No matching manual edits for --keep ' + [...unused].join(', '));
  if (check && pending.size) throw Error('Missing or outdated translations: ' +
    [...pending].map(([lang, todo]) => lang + ': ' + todo.join(', ')).join('\n'));

  // Validate all batches before touching the checkout. The model never chooses output paths or keys.
  for (const [lang, todo] of pending) {
    for (let i = 0; i < todo.length; i += 75) {
      const batch = todo.slice(i, i + 75);
      const messages = Object.fromEntries(batch.map(key =>
        [key, { text: en[key], description: en['@' + key]?.description }]));
      const result = await translate(lang, messages);
      if (Object.keys(result).length !== batch.length) throw Error(`${lang}: unexpected translation count`);
      for (const key of batch) {
        validateMessage(`${lang}:${key}`, en[key], result[key]);
        bundles[lang][key] = result[key];
        current[key][lang] = digest(result[key]);
      }
    }
  }

  const files = nativeResources(bundles);
  for (const [lang, bundle] of Object.entries(bundles)) {
    if (lang === 'en') continue;
    files[arb(lang)] = json({ '@@locale': lang, ...Object.fromEntries(keys.map(key => [key, bundle[key]])) });
  }
  // One line per source key keeps lockfile diffs small and independent of batch order.
  files[lock] = '{\n' + keys.map(key => {
    const record = Object.fromEntries(Object.keys(bundles).map(lang => [lang, current[key][lang]]));
    return `  "${key}": ${JSON.stringify(record)}`;
  }).join(',\n') + '\n}\n';
  const dirty = Object.keys(files).filter(path => files[path] !== read(path));
  if (check && dirty.length) throw Error('Run node tool/translate.mjs to update: ' + dirty.join(', '));
  for (const path of dirty) {
    mkdirSync(dirname(join(app, path)), { recursive: true });
    writeFileSync(join(app, path), files[path]);
  }
  return `${keys.length} messages in ${targets.size + 1} languages. ${dirty.length} files updated.`;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const { values } = parseArgs({ options: {
      check: { type: 'boolean' }, add: { type: 'string', multiple: true },
      keep: { type: 'string', multiple: true }, help: { type: 'boolean', short: 'h' },
    } });
    if (values.help) console.log('node tool/translate.mjs [--check | --add LANG | --keep LANG:KEY]');
    else console.log(await sync(values));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
