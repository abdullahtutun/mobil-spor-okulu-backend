import { createAppleTestChain } from '../../test/support/apple-chain';
import {
  APPLE_ROOT_CA_G3_PEM,
  AppleJwsError,
  verifyAppleJws,
} from './apple-jws';
import { X509Certificate } from 'node:crypto';

describe('verifyAppleJws', () => {
  const chain = createAppleTestChain();
  const roots = [chain.rootPem];

  it('sabitlenmiş köke giden zinciri ve imzayı kabul eder', () => {
    expect(verifyAppleJws(chain.sign({ a: 1 }), { roots })).toEqual({ a: 1 });
  });

  it('başka kök, bozuk imza, değiştirilmiş yük, zincirsiz başlık reddedilir', () => {
    expect(() =>
      verifyAppleJws(chain.signWithForeignRoot({ a: 1 }), { roots }),
    ).toThrow(AppleJwsError);
    const jws = chain.sign({ a: 1 });
    const [h, , s] = jws.split('.');
    const forged = `${h}.${Buffer.from('{"a":2}').toString('base64url')}.${s}`;
    expect(() => verifyAppleJws(forged, { roots })).toThrow('İmza geçersiz.');
    const noChain = `${Buffer.from('{"alg":"ES256"}').toString('base64url')}.e30.${s}`;
    expect(() => verifyAppleJws(noChain, { roots })).toThrow(AppleJwsError);
    expect(() => verifyAppleJws('abc', { roots })).toThrow(AppleJwsError);
  });

  it('varsayılan kök Apple Root CA - G3 (sabit parmak izi); test zinciri onunla geçmez', () => {
    expect(new X509Certificate(APPLE_ROOT_CA_G3_PEM).fingerprint256).toBe(
      '63:34:3A:BF:B8:9A:6A:03:EB:B5:7E:9B:3F:5F:A7:BE:7C:4F:5C:75:6F:30:17:B3:A8:C4:88:C3:65:3E:91:79',
    );
    expect(() => verifyAppleJws(chain.sign({}))).toThrow(
      'Kök sertifika Apple değil.',
    );
  });

  it('süresi dolmuş sertifika reddedilir', () => {
    expect(() =>
      verifyAppleJws(chain.sign({}), {
        roots,
        now: new Date(Date.now() + 90 * 86_400_000),
      }),
    ).toThrow('Sertifika süresi geçersiz.');
  });
});
