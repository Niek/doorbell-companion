import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const validCode = value => typeof value === 'string' && /^[A-Za-z0-9._-]+$/.test(value);

// Query each app independently. Never reuse an earlier code while a replacement is pending.
export async function declarationFor(appleId, all) {
  const rows = await all(`appEncryptionDeclarations?filter[app]=${appleId}&limit=200`);
  const active = rows.filter(({ attributes: a }) => a.platform?.toUpperCase() === 'IOS' &&
    !['EXPIRED', 'INVALID', 'REJECTED'].includes(a.appEncryptionDeclarationState));
  if (active.length !== 1) return { state: active.length ? 'AMBIGUOUS' : 'MISSING' };
  const [{ id, attributes: a }] = active;
  if (a.appEncryptionDeclarationState !== 'APPROVED') return { state: a.appEncryptionDeclarationState };
  if (!id || a.exempt !== false || a.availableOnFrenchStore !== true ||
      a.containsThirdPartyCryptography !== true || a.containsProprietaryCryptography !== false) {
    return { state: 'UNEXPECTED_DECLARATION' };
  }
  if (!validCode(a.codeValue)) return { state: 'MISSING_OR_INVALID_CODE' };
  return { state: 'APPROVED', id, code: a.codeValue };
}

export function requireApproval(declaration) {
  if (declaration.state !== 'APPROVED' || !declaration.id || !validCode(declaration.code)) {
    throw Error(`iOS encryption declaration: ${declaration.state}. Check App Store Connect before releasing.`);
  }
}

// Keep the code out of the checkout, command line and release logs.
export function withExportConfig(declaration, archive) {
  requireApproval(declaration);
  const dir = mkdtempSync(join(tmpdir(), 'companion-xcode-'));
  try {
    const file = join(dir, 'Export.xcconfig');
    writeFileSync(file, `EXPORT_COMPLIANCE_CODE = ${declaration.code}\n`, { mode: 0o600 });
    archive(file);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

export function verifyExportPlist(archive, declaration) {
  const file = join(archive, 'Products/Applications/Runner.app/Info.plist');
  const plist = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', file], { encoding: 'utf8' }));
  const code = plist.ITSEncryptionExportComplianceCode;
  if (plist.ITSAppUsesNonExemptEncryption !== true || !validCode(code) || (declaration && code !== declaration.code)) {
    throw Error('Incorrect export compliance settings in the archived Runner.app');
  }
}

export async function linkedDeclaration(request, id) {
  return (await request('GET', `builds/${id}/appEncryptionDeclaration`)).data;
}

export function matchesDeclaration(link, declaration) {
  return declaration.state === 'APPROVED' && link?.id === declaration.id &&
    link.attributes.appEncryptionDeclarationState === 'APPROVED';
}

// Xcode normally associates the code automatically. During an authorised release,
// repair a missing association only, then read it back before enabling testing.
export async function ensureDeclaration(request, build, declaration) {
  requireApproval(declaration);
  const { id } = build;
  if (build.encryption === false) throw Error('Build declares exempt encryption. Check the uploaded archive.');
  let link = await linkedDeclaration(request, id);
  if (!link) {
    await request('PATCH', `builds/${id}/relationships/appEncryptionDeclaration`,
      { type: 'appEncryptionDeclarations', id: declaration.id });
    link = await linkedDeclaration(request, id);
  }
  if (!matchesDeclaration(link, declaration)) throw Error('Unexpected or missing build encryption declaration');
  const current = (await request('GET', `builds/${id}?fields[builds]=usesNonExemptEncryption`)).data;
  if (current.attributes.usesNonExemptEncryption !== true) throw Error('Apple has not confirmed non-exempt encryption');
}
