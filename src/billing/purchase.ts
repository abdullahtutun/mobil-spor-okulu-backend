/**
 * Mağazadan bağımsız, doğrulanmış satın alma: `billing_apply_purchase`'ın
 * parametreleri. Mağaza yanıtlarını buna çeviren fonksiyonlar saf (birim
 * testli); ağ ve imza işleri `apple-*.ts` / `google-*.ts`'te.
 */
export type Store = 'app_store' | 'play_store';

export interface NormalizedPurchase {
  store: Store;
  /** Apple originalTransactionId / Google purchaseToken. */
  key: string;
  productId: string;
  expiresAt: Date | null;
  graceEndsAt: Date | null;
  willRenew: boolean;
  revoked: boolean;
  environment: string | null;
  /** appAccountToken / obfuscatedExternalAccountId (okul id'si), küçük harf. */
  accountToken: string | null;
  /**
   * Bu satın almanın yerini aldığı eski anahtar (Google `linkedPurchaseToken`:
   * paket değişikliği). Uygulanırken eskisi aynı işlemde kapatılır; yoksa
   * daha geç biten eski abonelik yenisini gölgede bırakırdı.
   */
  replacesKey?: string | null;
}

/** docs/api/billing.md ile aynı liste. */
export const PRODUCT_IDS = [
  'mso_baslangic_monthly',
  'mso_baslangic_yearly',
  'mso_standart_monthly',
  'mso_standart_yearly',
  'mso_profesyonel_monthly',
  'mso_profesyonel_yearly',
  'mso_kurumsal_monthly',
  'mso_kurumsal_yearly',
] as const;

const isProduct = (id: unknown): id is string =>
  typeof id === 'string' && (PRODUCT_IDS as readonly string[]).includes(id);

const dateOfMs = (value: unknown): Date | null =>
  typeof value === 'number' && Number.isFinite(value) ? new Date(value) : null;

const text = (value: unknown): string =>
  typeof value === 'string' ? value : '';

const lower = (value: unknown): string | null =>
  typeof value === 'string' && value !== '' ? value.toLowerCase() : null;

// ------------------------------------------------------------------ Apple

/**
 * StoreKit 2 JWSTransactionDecodedPayload (+ isteğe bağlı
 * JWSRenewalInfoDecodedPayload ve Server API'nin `status` değeri:
 * 1 active, 2 expired, 3 billing retry, 4 grace, 5 revoked).
 */
export function fromAppleTransaction(
  tx: Record<string, unknown>,
  renewal: Record<string, unknown> | null,
  status: number | null,
): NormalizedPurchase {
  const key = tx.originalTransactionId;
  if (typeof key !== 'string' || key === '') {
    throw new Error('originalTransactionId yok');
  }
  const revoked = tx.revocationDate != null || status === 5;
  const willRenew = renewal
    ? renewal.autoRenewStatus === 1
    : status === 1 || status === 3 || status === 4;
  return {
    store: 'app_store',
    key,
    productId: typeof tx.productId === 'string' ? tx.productId : '',
    expiresAt: dateOfMs(tx.expiresDate),
    graceEndsAt: renewal ? dateOfMs(renewal.gracePeriodExpiresDate) : null,
    willRenew: willRenew && !revoked,
    revoked,
    environment: typeof tx.environment === 'string' ? tx.environment : null,
    accountToken: lower(tx.appAccountToken),
  };
}

// ----------------------------------------------------------------- Google

/**
 * `purchases.subscriptionsv2.get` yanıtı (SubscriptionPurchaseV2). Ürün:
 * satır kalemindeki abonelik kimliği listedeyse o; değilse
 * `<abonelik>_<basePlanId>` (Play'de mso_<paket> aboneliği ve monthly/yearly
 * temel planları olarak kurulduysa).
 */
export function googleProductOf(lineItem: Record<string, unknown>): string {
  const product = lineItem.productId;
  if (isProduct(product)) return product;
  const offer = lineItem.offerDetails as Record<string, unknown> | undefined;
  const basePlan = offer?.basePlanId;
  if (typeof product === 'string' && typeof basePlan === 'string') {
    const joined = `${product}_${basePlan}`;
    if (isProduct(joined)) return joined;
  }
  return typeof product === 'string' ? product : '';
}

export function fromGooglePurchase(
  purchaseToken: string,
  body: Record<string, unknown>,
  options: { revoked?: boolean; now?: Date } = {},
): NormalizedPurchase {
  const now = options.now ?? new Date();
  const items = Array.isArray(body.lineItems)
    ? (body.lineItems as Record<string, unknown>[])
    : [];
  // Birden çok kalem olursa en geç biteni.
  const item =
    items
      .slice()
      .sort(
        (a, b) =>
          Date.parse(text(b.expiryTime)) - Date.parse(text(a.expiryTime)),
      )[0] ?? {};
  const expiryMs = Date.parse(text(item.expiryTime));
  const expiry = Number.isFinite(expiryMs) ? new Date(expiryMs) : null;
  const state = text(body.subscriptionState);
  const autoRenew =
    (item.autoRenewingPlan as Record<string, unknown> | undefined)
      ?.autoRenewEnabled === true;
  const ids = body.externalAccountIdentifiers as
    Record<string, unknown> | undefined;

  let expiresAt = expiry;
  let graceEndsAt: Date | null = null;
  let willRenew = autoRenew;
  switch (state) {
    case 'SUBSCRIPTION_STATE_ACTIVE':
    case 'SUBSCRIPTION_STATE_CANCELED': // dönem sonuna kadar geçerli
      break;
    case 'SUBSCRIPTION_STATE_IN_GRACE_PERIOD':
      // Dönem bitti; Play yeniden deniyor, kalem süresi bekleme sonu.
      graceEndsAt = expiry;
      expiresAt = expiry && expiry < now ? expiry : now;
      willRenew = true;
      break;
    default:
      // ON_HOLD, PAUSED, EXPIRED, PENDING_PURCHASE_CANCELED: erişim yok.
      expiresAt = expiry && expiry < now ? expiry : now;
      willRenew = state === 'SUBSCRIPTION_STATE_ON_HOLD' ? autoRenew : false;
  }
  const revoked = options.revoked === true;
  return {
    store: 'play_store',
    key: purchaseToken,
    productId: googleProductOf(item),
    expiresAt: revoked ? now : expiresAt,
    graceEndsAt: revoked ? null : graceEndsAt,
    willRenew: willRenew && !revoked,
    revoked,
    environment: body.testPurchase ? 'test' : 'production',
    accountToken: lower(ids?.obfuscatedExternalAccountId),
    replacesKey:
      typeof body.linkedPurchaseToken === 'string' &&
      body.linkedPurchaseToken !== '' &&
      body.linkedPurchaseToken !== purchaseToken
        ? body.linkedPurchaseToken
        : null,
  };
}
