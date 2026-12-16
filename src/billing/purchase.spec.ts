import {
  fromAppleTransaction,
  fromGooglePurchase,
  googleProductOf,
} from './purchase';

const NOW = new Date('2026-12-01T10:00:00Z');
const DAY = 86_400_000;

describe('fromAppleTransaction', () => {
  const tx = {
    originalTransactionId: '100',
    productId: 'mso_standart_yearly',
    expiresDate: NOW.getTime() + DAY,
    appAccountToken: 'B0000000-0000-4000-8000-000000000001',
    environment: 'Production',
  };

  it("hesap token'ını küçük harfe çevirir, yenilemeyi renewal bilgisinden alır", () => {
    const p = fromAppleTransaction(tx, { autoRenewStatus: 0 }, 1);
    expect(p).toMatchObject({
      store: 'app_store',
      key: '100',
      productId: 'mso_standart_yearly',
      willRenew: false,
      revoked: false,
      accountToken: 'b0000000-0000-4000-8000-000000000001',
    });
  });

  it('iade (revocationDate ya da status 5) iptaldir ve yenilenmez', () => {
    expect(
      fromAppleTransaction({ ...tx, revocationDate: 1 }, null, 1),
    ).toMatchObject({
      revoked: true,
      willRenew: false,
    });
    expect(fromAppleTransaction(tx, null, 5).revoked).toBe(true);
  });

  it('grace süresi renewal bilgisinden', () => {
    const p = fromAppleTransaction(
      tx,
      { autoRenewStatus: 1, gracePeriodExpiresDate: NOW.getTime() + 3 * DAY },
      4,
    );
    expect(p.graceEndsAt?.getTime()).toBe(NOW.getTime() + 3 * DAY);
    expect(p.willRenew).toBe(true);
  });
});

describe('Google', () => {
  const item = (state: string, expiry: number, renew = true) => ({
    subscriptionState: state,
    externalAccountIdentifiers: { obfuscatedExternalAccountId: 'S' },
    lineItems: [
      {
        productId: 'mso_baslangic_monthly',
        expiryTime: new Date(expiry).toISOString(),
        autoRenewingPlan: { autoRenewEnabled: renew },
      },
    ],
  });

  it('ürün: liste kimliği ya da abonelik + temel plan', () => {
    expect(googleProductOf({ productId: 'mso_kurumsal_yearly' })).toBe(
      'mso_kurumsal_yearly',
    );
    expect(
      googleProductOf({
        productId: 'mso_kurumsal',
        offerDetails: { basePlanId: 'monthly' },
      }),
    ).toBe('mso_kurumsal_monthly');
  });

  it('ACTIVE: dönem sonu kalem süresi; CANCELED: süre sonuna kadar, yenilenmez', () => {
    const a = fromGooglePurchase(
      't',
      item('SUBSCRIPTION_STATE_ACTIVE', NOW.getTime() + DAY),
      { now: NOW },
    );
    expect(a).toMatchObject({
      willRenew: true,
      accountToken: 's',
      environment: 'production',
    });
    expect(a.expiresAt?.getTime()).toBe(NOW.getTime() + DAY);
    const c = fromGooglePurchase(
      't',
      item('SUBSCRIPTION_STATE_CANCELED', NOW.getTime() + DAY, false),
      { now: NOW },
    );
    expect(c.willRenew).toBe(false);
    expect(c.expiresAt?.getTime()).toBe(NOW.getTime() + DAY);
  });

  it('linkedPurchaseToken: paket değişikliğinde eski anahtar replacesKey olur', () => {
    const body = {
      ...item('SUBSCRIPTION_STATE_ACTIVE', NOW.getTime() + DAY),
      linkedPurchaseToken: 'old',
    };
    expect(fromGooglePurchase('t', body, { now: NOW }).replacesKey).toBe('old');
    expect(
      fromGooglePurchase('t', item('SUBSCRIPTION_STATE_ACTIVE', NOW.getTime() + DAY), {
        now: NOW,
      }).replacesKey,
    ).toBeNull();
    expect(
      fromGooglePurchase('t', { ...body, linkedPurchaseToken: 't' }, { now: NOW })
        .replacesKey,
    ).toBeNull();
  });

  it('IN_GRACE_PERIOD: dönem bitti, bekleme kalem süresi kadar', () => {
    const g = fromGooglePurchase(
      't',
      item('SUBSCRIPTION_STATE_IN_GRACE_PERIOD', NOW.getTime() + 2 * DAY),
      { now: NOW },
    );
    expect(g.expiresAt).toEqual(NOW);
    expect(g.graceEndsAt?.getTime()).toBe(NOW.getTime() + 2 * DAY);
  });

  it('ON_HOLD / EXPIRED: erişim yok; revoked: hemen biter', () => {
    const h = fromGooglePurchase(
      't',
      item('SUBSCRIPTION_STATE_ON_HOLD', NOW.getTime() + DAY),
      { now: NOW },
    );
    expect(h.expiresAt).toEqual(NOW);
    const r = fromGooglePurchase(
      't',
      item('SUBSCRIPTION_STATE_ACTIVE', NOW.getTime() + DAY),
      { now: NOW, revoked: true },
    );
    expect(r).toMatchObject({
      revoked: true,
      willRenew: false,
      graceEndsAt: null,
    });
    expect(r.expiresAt).toEqual(NOW);
  });
});
