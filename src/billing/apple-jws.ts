import { X509Certificate, verify as cryptoVerify } from 'node:crypto';

/**
 * Apple'ın imzalı JWS'leri (StoreKit 2 `signedTransaction`, App Store Server
 * Notifications V2 `signedPayload`, `signedTransactionInfo`,
 * `signedRenewalInfo`): başlıktaki x5c zinciri Apple Root CA - G3'e kadar
 * doğrulanır, sonra imza (ES256) yaprak sertifikanın anahtarıyla.
 *
 * Apple'ın kendi kütüphanesinin (app-store-server-library) yaptığı denetimler:
 *   - zincir: yaprak → ara → kök, her biri bir üsttekince imzalı ve
 *     şu an geçerli; kök sabitlenmiş sertifikayla aynı (parmak izi);
 *   - yaprakta 1.2.840.113635.100.6.11.1, arada 1.2.840.113635.100.6.2.1
 *     uzantısı (Apple'ın "Mac App Store and iTunes Store Receipt Signing"
 *     işaretleri).
 * OCSP (iptal) denetimi yapılmaz; Apple'ın kütüphanesinde de isteğe bağlı.
 */

/** Apple Root CA - G3 (https://www.apple.com/certificateauthority/), SHA-256 63:34:3A:BF…:91:79. */
export const APPLE_ROOT_CA_G3_PEM = `-----BEGIN CERTIFICATE-----
MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwS
QXBwbGUgUm9vdCBDQSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9u
IEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcN
MTQwNDMwMTgxOTA2WhcNMzkwNDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBS
b290IENBIC0gRzMxJjAkBgNVBAsMHUFwcGxlIENlcnRpZmljYXRpb24gQXV0aG9y
aXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzB2MBAGByqGSM49
AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHcFBbZDuWmBSp3ZHtf
TjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA/VhYDKX1DyxNB0cTddqXl5dvMVztK517
IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySr
MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gA
MGUCMQCD6cHEFl4aXTQY2e3v9GwOAEZLuN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4
at+qIxUCMG1mihDK1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM
6BgD56KyKA==
-----END CERTIFICATE-----
`;

// DER kodlu OID'ler (06 0A …).
const LEAF_OID = Buffer.from('060a2a864886f76364060b01', 'hex');
const INTERMEDIATE_OID = Buffer.from('060a2a864886f76364060201', 'hex');

export class AppleJwsError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'AppleJwsError';
  }
}

export interface AppleJwsOptions {
  /** Sabitlenmiş kökler; varsayılan Apple Root CA - G3. Testler kendi kökünü verir. */
  roots?: readonly string[];
  now?: Date;
}

function b64urlJson(part: string): Record<string, unknown> {
  try {
    const value: unknown = JSON.parse(
      Buffer.from(part, 'base64url').toString('utf8'),
    );
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      return value as Record<string, unknown>;
    }
  } catch {
    // aşağıda
  }
  throw new AppleJwsError('JWS çözülemedi.');
}

function validAt(cert: X509Certificate, now: Date): boolean {
  return (
    new Date(cert.validFrom).getTime() <= now.getTime() &&
    now.getTime() <= new Date(cert.validTo).getTime()
  );
}

/** İmzayı ve zinciri doğrular, yükü döner; olmazsa `AppleJwsError`. */
export function verifyAppleJws(
  jws: string,
  options: AppleJwsOptions = {},
): Record<string, unknown> {
  if (typeof jws !== 'string') throw new AppleJwsError('JWS eksik.');
  const parts = jws.split('.');
  if (parts.length !== 3) throw new AppleJwsError('JWS biçimi geçersiz.');
  const header = b64urlJson(parts[0]);
  if (header.alg !== 'ES256') throw new AppleJwsError('Beklenmeyen algoritma.');
  const x5c = header.x5c;
  if (
    !Array.isArray(x5c) ||
    x5c.length !== 3 ||
    !x5c.every((c) => typeof c === 'string')
  ) {
    throw new AppleJwsError('Sertifika zinciri eksik.');
  }
  const now = options.now ?? new Date();
  let chain: X509Certificate[];
  try {
    chain = x5c.map((der) => new X509Certificate(Buffer.from(der, 'base64')));
  } catch {
    throw new AppleJwsError('Sertifika okunamadı.');
  }
  const [leaf, intermediate, root] = chain;
  const pinned = (options.roots ?? [APPLE_ROOT_CA_G3_PEM]).map(
    (pem) => new X509Certificate(pem).fingerprint256,
  );
  if (!pinned.includes(root.fingerprint256)) {
    throw new AppleJwsError('Kök sertifika Apple değil.');
  }
  if (
    !leaf.verify(intermediate.publicKey) ||
    !intermediate.verify(root.publicKey) ||
    !leaf.checkIssued(intermediate) ||
    !intermediate.checkIssued(root)
  ) {
    throw new AppleJwsError('Sertifika zinciri doğrulanamadı.');
  }
  if (!chain.every((c) => validAt(c, now))) {
    throw new AppleJwsError('Sertifika süresi geçersiz.');
  }
  if (!intermediate.ca) throw new AppleJwsError('Ara sertifika CA değil.');
  if (
    !leaf.raw.includes(LEAF_OID) ||
    !intermediate.raw.includes(INTERMEDIATE_OID)
  ) {
    throw new AppleJwsError('Apple imza uzantısı yok.');
  }
  const signature = Buffer.from(parts[2], 'base64url');
  const ok = cryptoVerify(
    'sha256',
    Buffer.from(`${parts[0]}.${parts[1]}`),
    { key: leaf.publicKey, dsaEncoding: 'ieee-p1363' },
    signature,
  );
  if (!ok) throw new AppleJwsError('İmza geçersiz.');
  return b64urlJson(parts[1]);
}
