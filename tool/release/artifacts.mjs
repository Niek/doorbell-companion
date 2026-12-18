import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import { join } from 'node:path';
import { verifyExportPlist } from './encryption.mjs';

// Adapted from Doorbell Companion's AAB reader. The base manifest is an
// Android resource protobuf, not text XML. No bundletool install required.
export function readAabManifest(aabPath) {
  if (!fs.existsSync(aabPath)) throw new Error(`Missing ${aabPath}`);
  const buf = execFileSync('unzip', ['-p', aabPath, 'base/manifest/AndroidManifest.xml'], { maxBuffer: 16 * 1024 * 1024 });
  const readVarint = (b, o) => {
    let v = 0n, s = 0n;
    while (o < b.length) {
      const byte = BigInt(b[o++]);
      v |= (byte & 0x7fn) << s;
      if ((byte & 0x80n) === 0n) return [Number(v), o];
      s += 7n;
    }
    throw new Error('Truncated protobuf varint');
  };
  const fields = (b) => {
    const out = [];
    for (let o = 0; o < b.length;) {
      const [tag, o1] = readVarint(b, o);
      const n = tag >>> 3, w = tag & 7;
      if (w === 0) { const [v, o2] = readVarint(b, o1); out.push([n, w, v]); o = o2; }
      else if (w === 2) { const [l, o2] = readVarint(b, o1); out.push([n, w, b.subarray(o2, o2 + l)]); o = o2 + l;
        if (o > b.length) throw Error('Truncated protobuf field'); }
      else if (w === 5) { out.push([n, w, b.readUInt32LE(o1)]); o = o1 + 4; }
      else if (w === 1) { out.push([n, w, b.readBigUInt64LE(o1)]); o = o1 + 8; }
      else throw new Error(`Unsupported protobuf wire type ${w}`);
    }
    return out;
  };
  const root = fields(buf).find(([n, w]) => n === 1 && w === 2)?.[2];
  const elem = root ? fields(root) : [];
  if (elem.find(([n, w]) => n === 3 && w === 2)?.[2]?.toString('utf8') !== 'manifest') {
    throw new Error(`Invalid AndroidManifest.xml in ${aabPath}`);
  }
  const attrs = {};
  for (const [n, w, v] of elem) {
    if (n !== 4 || w !== 2) continue;
    const af = fields(v);
    const name = af.find(([fn, fw]) => fn === 2 && fw === 2)?.[2]?.toString('utf8');
    const raw = af.find(([fn, fw]) => fn === 3 && fw === 2)?.[2]?.toString('utf8');
    const compiled = af.find(([fn, fw]) => fn === 6 && fw === 2)?.[2];
    let intVal, strVal;
    if (compiled) {
      const cf = fields(compiled);
      const strMsg = cf.find(([fn, fw]) => (fn === 2 || fn === 3) && fw === 2)?.[2];
      if (strMsg) strVal = fields(strMsg).find(([fn, fw]) => fn === 1 && fw === 2)?.[2]?.toString('utf8');
      const prim = cf.find(([fn, fw]) => fn === 7 && fw === 2)?.[2];
      if (prim) intVal = fields(prim).find(([fn, fw]) => (fn === 6 || fn === 7) && fw === 0)?.[2];
    }
    if (name) attrs[name] = intVal !== undefined ? String(intVal) : (strVal || raw || '');
  }
  return { pkg: attrs.package, version: attrs.versionName, build: attrs.versionCode };
}

function verifyIdentity(actual, app, target) {
  if (actual.pkg !== app.pkg || actual.version !== target.version || actual.build !== String(target.build)) {
    throw Error(`Unexpected artifact: ${actual.pkg} ${actual.version} (${actual.build})`);
  }
}

const read = (command, args, env) => execFileSync(command, args, { encoding: 'utf8', env }).trim();

export function verifyBundle(file, app, target, env) {
  verifyIdentity(readAabManifest(file), app, target);
  const cert = read('keytool', ['-J-Duser.language=en', '-printcert', '-jarfile', file], env);
  const hashes = [...cert.matchAll(/SHA256:\s*([A-F0-9:]+)/g)];
  if (hashes.length !== 1 || hashes[0][1] !== app.uploadCertificate) {
    throw Error('Unexpected Android signer. Check the upload certificate in Play Console.');
  }
  const signature = read('jarsigner', ['-J-Duser.language=en', '-verify', file], env);
  if (!signature.includes('jar verified.') || signature.includes('unsigned entries')) throw Error('Invalid AAB signature');
}

export function verifyArchive(archive, app, target, declaration) {
  const p = JSON.parse(read('plutil', ['-extract', 'ApplicationProperties', 'json', '-o', '-', join(archive, 'Info.plist')]));
  verifyIdentity({ pkg: p.CFBundleIdentifier, version: p.CFBundleShortVersionString, build: p.CFBundleVersion }, app, target);
  if (p.Team !== app.team || p.ApplicationPath !== 'Applications/Runner.app') throw Error('Unexpected iOS archive team or path');
  verifyExportPlist(archive, declaration);
  execFileSync('codesign', ['--verify', '--deep', '--strict', join(archive, 'Products', p.ApplicationPath)]);
}
