import { execFileSync } from 'node:child_process';
import {
  createPrivateKey,
  sign as cryptoSign,
  X509Certificate,
} from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

/**
 * Apple'ınkine benzeyen bir test zinciri (kök → ara → yaprak, P-256) ve onunla
 * imzalı JWS. Ara ve yaprak Apple'ın işaret uzantılarını taşır
 * (1.2.840.113635.100.6.2.1 / 1.2.840.113635.100.6.11.1), böylece
 * `verifyAppleJws` Apple'ın köküyle yaptığı denetimin aynısını yapar; testler
 * yalnızca kökü (`APPLE_ROOTS`) değiştirir. `openssl` CLI gerekir.
 */
export interface AppleTestChain {
  rootPem: string;
  sign(payload: Record<string, unknown>): string;
  /** Aynı yükü başka (sabitlenmemiş) kökle imzalar — reddedilmeli. */
  signWithForeignRoot(payload: Record<string, unknown>): string;
}

function openssl(dir: string, args: string[]): void {
  execFileSync('openssl', args, { cwd: dir, stdio: 'pipe' });
}

function buildChain(dir: string, prefix: string) {
  const ext = join(dir, `${prefix}.ext`);
  writeFileSync(
    ext,
    [
      '[ca]',
      'basicConstraints=critical,CA:TRUE',
      'keyUsage=critical,keyCertSign,cRLSign',
      '[inter]',
      'basicConstraints=critical,CA:TRUE,pathlen:0',
      'keyUsage=critical,keyCertSign,cRLSign',
      '1.2.840.113635.100.6.2.1=ASN1:NULL',
      '[leaf]',
      'basicConstraints=critical,CA:FALSE',
      'keyUsage=critical,digitalSignature',
      '1.2.840.113635.100.6.11.1=ASN1:NULL',
      '',
    ].join('\n'),
  );
  const key = (name: string) =>
    openssl(dir, [
      'ecparam',
      '-name',
      'prime256v1',
      '-genkey',
      '-noout',
      '-out',
      `${prefix}-${name}.key`,
    ]);
  for (const n of ['root', 'inter', 'leaf']) key(n);
  openssl(dir, [
    'req',
    '-x509',
    '-new',
    '-key',
    `${prefix}-root.key`,
    '-days',
    '30',
    '-subj',
    `/CN=${prefix} Test Root`,
    '-out',
    `${prefix}-root.pem`,
    '-extensions',
    'ca',
    '-config',
    ext,
  ]);
  const issue = (name: string, issuer: string, section: string) => {
    openssl(dir, [
      'req',
      '-new',
      '-key',
      `${prefix}-${name}.key`,
      '-subj',
      `/CN=${prefix} Test ${name}`,
      '-out',
      `${prefix}-${name}.csr`,
    ]);
    openssl(dir, [
      'x509',
      '-req',
      '-in',
      `${prefix}-${name}.csr`,
      '-CA',
      `${prefix}-${issuer}.pem`,
      '-CAkey',
      `${prefix}-${issuer}.key`,
      '-CAcreateserial',
      '-days',
      '30',
      '-out',
      `${prefix}-${name}.pem`,
      '-extfile',
      ext,
      '-extensions',
      section,
    ]);
  };
  issue('inter', 'root', 'inter');
  issue('leaf', 'inter', 'leaf');
  const read = (f: string) => readFileSync(join(dir, f), 'utf8');
  const der = (f: string) =>
    new X509Certificate(read(f)).raw.toString('base64');
  return {
    rootPem: read(`${prefix}-root.pem`),
    x5c: [
      der(`${prefix}-leaf.pem`),
      der(`${prefix}-inter.pem`),
      der(`${prefix}-root.pem`),
    ],
    leafKey: createPrivateKey(read(`${prefix}-leaf.key`)),
  };
}

export function createAppleTestChain(): AppleTestChain {
  const dir = mkdtempSync(join(tmpdir(), 'mso-apple-chain-'));
  try {
    const pinned = buildChain(dir, 'pinned');
    const foreign = buildChain(dir, 'foreign');
    const signer =
      (c: typeof pinned) =>
      (payload: Record<string, unknown>): string => {
        const head = Buffer.from(
          JSON.stringify({ alg: 'ES256', x5c: c.x5c }),
        ).toString('base64url');
        const body = Buffer.from(JSON.stringify(payload)).toString('base64url');
        const sig = cryptoSign('sha256', Buffer.from(`${head}.${body}`), {
          key: c.leafKey,
          dsaEncoding: 'ieee-p1363',
        }).toString('base64url');
        return `${head}.${body}.${sig}`;
      };
    return {
      rootPem: pinned.rootPem,
      sign: signer(pinned),
      signWithForeignRoot: signer(foreign),
    };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
