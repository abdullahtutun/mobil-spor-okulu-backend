import { Inject, Injectable, Logger } from '@nestjs/common';
import { z } from 'zod';
import type { Envelope } from '../accounts/accounts.repository';
import type { RequestAuth } from '../auth/request/jwt-verifier.service';
import { APP_CONFIG } from '../config/config.module';
import type { AppConfig } from '../config/env.schema';
import { DbContextService } from '../db/db-context.service';
import { AppleJwsError, verifyAppleJws } from './apple-jws';
import { BillingRepository } from './billing.repository';
import {
  fromAppleTransaction,
  fromGooglePurchase,
  type NormalizedPurchase,
} from './purchase';
import {
  AppleServerApi,
  BillingConfigError,
  GoogleOidcVerifier,
  GooglePlayApi,
} from './store-clients';

/** Apple JWS köklerinin enjeksiyonu (testler kendi kökünü verir). */
export const APPLE_ROOTS = Symbol('APPLE_ROOTS');

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export const appleVerifyBody = z.object({
  signedTransaction: z.string().min(10).max(20_000),
});
export const googleVerifyBody = z.object({
  productId: z.string().min(1).max(200),
  purchaseToken: z.string().min(1).max(512),
});

const err = (message: string, code: string): Envelope => ({
  success: false,
  code,
  message,
  data: null,
});
const UNAVAILABLE = err(
  'Ödeme doğrulaması şu an yapılamıyor. Lütfen daha sonra tekrar deneyin.',
  'internal',
);

/** Webhook sonucu: HTTP durumu (mağaza 2xx dışını yeniden dener). */
export interface WebhookReply {
  status: number;
  body: unknown;
}

/**
 * Mağaza içi abonelik (docs/api/billing.md). Kurallar:
 * - Doğrulama uçlarını yalnızca `school.manage` sahibi çağırır; okul
 *   token'dan, satın almanın hesap token'ı (appAccountToken /
 *   obfuscatedExternalAccountId) bu okulun id'si olmalı.
 * - Mağazanın söylediği her şey sunucuda doğrulanır (Apple: JWS zinciri +
 *   Server API; Google: Play Developer API). İstemcinin gövdesindeki ürün
 *   ya da tarih hiçbir zaman yazılmaz.
 * - Yazım tek yoldan: `billing_apply_purchase` (service_role), bağlama
 *   çakışması orada.
 */
@Injectable()
export class BillingService {
  private readonly logger = new Logger(BillingService.name);

  constructor(
    @Inject(APP_CONFIG) private readonly config: AppConfig,
    private readonly db: DbContextService,
    private readonly repo: BillingRepository,
    private readonly apple: AppleServerApi,
    private readonly play: GooglePlayApi,
    private readonly oidc: GoogleOidcVerifier,
    @Inject(APPLE_ROOTS) private readonly appleRoots: readonly string[],
  ) {}

  // ------------------------------------------------------------- doğrulama

  private async callerSchool(
    auth: RequestAuth,
  ): Promise<{ schoolId: string } | Envelope> {
    if (auth.role !== 'authenticated') {
      return err('Bu işlemi gerçekleştirmek için yetkiniz yok.', 'forbidden');
    }
    const caller = await this.db.withUser(auth.claims, (c) =>
      this.repo.caller(c),
    );
    if (!caller.schoolId || !caller.canManage) {
      return err(
        'Aboneliği yalnızca okulun genel müdürü yönetebilir.',
        'forbidden',
      );
    }
    return { schoolId: caller.schoolId };
  }

  private async apply(
    schoolId: string,
    purchase: NormalizedPurchase,
  ): Promise<Envelope> {
    return this.db.withRole('service_role', async (c) => {
      // Paket değişikliği: önce eskisi kapanır, aynı işlemde.
      if (purchase.replacesKey && !purchase.revoked) {
        await this.repo.supersede(
          c,
          schoolId,
          purchase.store,
          purchase.replacesKey,
        );
      }
      return this.repo.apply(c, schoolId, purchase);
    });
  }

  private verifyJws(jws: string): Record<string, unknown> {
    return verifyAppleJws(jws, { roots: this.appleRoots });
  }

  /** Server API'den en güncel işlem + yenileme bilgisi. */
  private async appleLatest(
    originalTransactionId: string,
    environment: string | null,
  ): Promise<NormalizedPurchase | null> {
    const body = await this.apple.subscriptionStatuses(
      originalTransactionId,
      environment,
    );
    const groups = Array.isArray(body.data)
      ? (body.data as Record<string, unknown>[])
      : [];
    for (const group of groups) {
      const last = Array.isArray(group.lastTransactions)
        ? (group.lastTransactions as Record<string, unknown>[])
        : [];
      for (const item of last) {
        if (item.originalTransactionId !== originalTransactionId) continue;
        const tx = this.verifyJws(
          typeof item.signedTransactionInfo === 'string'
            ? item.signedTransactionInfo
            : '',
        );
        const renewal =
          typeof item.signedRenewalInfo === 'string'
            ? this.verifyJws(item.signedRenewalInfo)
            : null;
        return fromAppleTransaction(
          tx,
          renewal,
          typeof item.status === 'number' ? item.status : null,
        );
      }
    }
    return null;
  }

  async verifyApple(auth: RequestAuth, raw: unknown): Promise<Envelope> {
    const parsed = appleVerifyBody.safeParse(raw);
    if (!parsed.success) return err('signedTransaction eksik.', 'validation');
    const who = await this.callerSchool(auth);
    if (!('schoolId' in who)) return who;

    let tx: Record<string, unknown>;
    try {
      tx = this.verifyJws(parsed.data.signedTransaction);
    } catch (error) {
      this.logger.warn(
        { err: (error as Error).message },
        'Apple işlemi doğrulanamadı',
      );
      return err('Satın alma doğrulanamadı.', 'validation');
    }
    if (tx.bundleId !== this.config.APPLE_BUNDLE_ID) {
      return err('Satın alma bu uygulamaya ait değil.', 'validation');
    }
    const local = fromAppleTransaction(tx, null, null);
    if (local.accountToken !== who.schoolId.toLowerCase()) {
      return err('Satın alma bu okul için yapılmamış.', 'validation');
    }

    let purchase: NormalizedPurchase;
    try {
      purchase =
        (await this.appleLatest(local.key, local.environment)) ?? local;
    } catch (error) {
      return this.storeFailure('Apple', error);
    }
    // Hesap token'ı ilk işlemdekidir; yenileme işleminde de aynı olmalı.
    purchase.accountToken ??= local.accountToken;
    return this.apply(who.schoolId, purchase);
  }

  async verifyGoogle(auth: RequestAuth, raw: unknown): Promise<Envelope> {
    const parsed = googleVerifyBody.safeParse(raw);
    if (!parsed.success) {
      return err('productId ve purchaseToken gerekli.', 'validation');
    }
    const who = await this.callerSchool(auth);
    if (!('schoolId' in who)) return who;

    let body: Record<string, unknown> | null;
    try {
      body = await this.play.subscription(parsed.data.purchaseToken);
    } catch (error) {
      return this.storeFailure('Google', error);
    }
    if (!body) return err('Satın alma bulunamadı.', 'validation');
    if (body.subscriptionState === 'SUBSCRIPTION_STATE_PENDING') {
      return err(
        'Ödeme henüz tamamlanmadı. Onaylanınca paketiniz açılacak.',
        'validation',
      );
    }
    const purchase = fromGooglePurchase(parsed.data.purchaseToken, body);
    if (purchase.accountToken !== who.schoolId.toLowerCase()) {
      return err('Satın alma bu okul için yapılmamış.', 'validation');
    }
    const result = await this.apply(who.schoolId, purchase);
    if (result.success) await this.acknowledgeQuietly(body, purchase.key);
    return result;
  }

  /** Onaylanmayan Play satın alması 3 gün sonra iade edilir. */
  private async acknowledgeQuietly(
    body: Record<string, unknown>,
    token: string,
  ): Promise<void> {
    if (body.acknowledgementState !== 'ACKNOWLEDGEMENT_STATE_PENDING') return;
    const items = Array.isArray(body.lineItems)
      ? (body.lineItems as Record<string, unknown>[])
      : [];
    const subscriptionId = items[0]?.productId;
    if (typeof subscriptionId !== 'string') return;
    try {
      await this.play.acknowledge(subscriptionId, token);
    } catch (error) {
      // RTDN ya da bir sonraki doğrulama yeniden dener.
      this.logger.error(
        { err: (error as Error).message },
        'Play satın alması onaylanamadı',
      );
    }
  }

  private storeFailure(store: string, error: unknown): Envelope {
    if (error instanceof BillingConfigError) {
      this.logger.error(`${store} abonelik ayarı eksik: ${error.message}`);
    } else if (error instanceof AppleJwsError) {
      this.logger.error(
        `${store} Server API yanıtı doğrulanamadı: ${error.message}`,
      );
    } else {
      this.logger.error(
        { err: (error as Error).message },
        `${store} mağaza isteği başarısız`,
      );
    }
    return UNAVAILABLE;
  }

  // ------------------------------------------------- sunucudan sunucuya

  /** Bildirimin okulu: bağlı anahtar, yoksa hesap token'ı (varsa). */
  private async schoolFor(p: NormalizedPurchase): Promise<string | null> {
    return this.db.withRole('service_role', async (c) => {
      const bound = await this.repo.purchaseSchool(c, p.store, p.key);
      if (bound) return bound;
      if (p.accountToken && UUID.test(p.accountToken)) {
        return (await this.repo.schoolExists(c, p.accountToken))
          ? p.accountToken
          : null;
      }
      return null;
    });
  }

  private async applyNotification(
    p: NormalizedPurchase,
    source: string,
  ): Promise<WebhookReply> {
    const school = await this.schoolFor(p);
    if (!school) {
      this.logger.warn(
        `${source}: satın alma hiçbir okula bağlanamadı; atlandı`,
      );
      return { status: 200, body: {} };
    }
    const result = await this.apply(school, p);
    if (!result.success) {
      // Çakışma / bilinmeyen ürün: yeniden denemek değiştirmez.
      this.logger.warn(
        { code: result.code },
        `${source}: abonelik güncellenmedi: ${result.message ?? ''}`,
      );
    }
    return { status: 200, body: {} };
  }

  /** App Store Server Notifications V2: `{ signedPayload }`. */
  async appleNotification(raw: unknown): Promise<WebhookReply> {
    const signed = (raw as { signedPayload?: unknown } | null)?.signedPayload;
    if (typeof signed !== 'string') {
      return { status: 400, body: err('signedPayload eksik.', 'validation') };
    }
    let payload: Record<string, unknown>;
    try {
      payload = this.verifyJws(signed);
    } catch (error) {
      this.logger.warn(
        { err: (error as Error).message },
        'Apple bildirimi doğrulanamadı',
      );
      return { status: 400, body: err('İmza geçersiz.', 'validation') };
    }
    const data = (payload.data ?? {}) as Record<string, unknown>;
    if (
      data.bundleId !== undefined &&
      data.bundleId !== this.config.APPLE_BUNDLE_ID
    ) {
      return { status: 200, body: {} };
    }
    if (typeof data.signedTransactionInfo !== 'string') {
      // TEST ve işlemsiz bildirimler.
      return { status: 200, body: {} };
    }
    let purchase: NormalizedPurchase;
    try {
      const tx = this.verifyJws(data.signedTransactionInfo);
      if (tx.bundleId !== this.config.APPLE_BUNDLE_ID) {
        return { status: 200, body: {} };
      }
      const renewal =
        typeof data.signedRenewalInfo === 'string'
          ? this.verifyJws(data.signedRenewalInfo)
          : null;
      const status = typeof data.status === 'number' ? data.status : null;
      purchase = fromAppleTransaction(tx, renewal, status);
      if (
        payload.notificationType === 'REFUND' ||
        payload.notificationType === 'REVOKE'
      ) {
        purchase.revoked = true;
        purchase.willRenew = false;
      }
    } catch (error) {
      this.logger.warn(
        { err: (error as Error).message },
        'Apple bildirimindeki işlem doğrulanamadı',
      );
      return { status: 400, body: err('İmza geçersiz.', 'validation') };
    }
    return this.applyNotification(
      purchase,
      `Apple ${String(payload.notificationType)}`,
    );
  }

  /** RTDN push'u kimden geliyor: OIDC ya da ?token=. */
  async rtdnAuthorized(
    authorization: string | undefined,
    token: string | undefined,
  ): Promise<boolean | 'unconfigured'> {
    const audience = this.config.GOOGLE_RTDN_AUDIENCE;
    const shared = this.config.GOOGLE_RTDN_TOKEN;
    if (audience) {
      const bearer = /^Bearer (.+)$/i.exec(authorization ?? '')?.[1];
      if (
        bearer &&
        (await this.oidc.verify(
          bearer,
          audience,
          this.config.GOOGLE_RTDN_SERVICE_ACCOUNT_EMAIL,
        ))
      ) {
        return true;
      }
    }
    if (shared) {
      return typeof token === 'string' && timingSafeEqualText(token, shared);
    }
    return audience ? false : 'unconfigured';
  }

  /** Google RTDN (Pub/Sub push). */
  async googleRtdn(
    raw: unknown,
    authorization: string | undefined,
    token: string | undefined,
  ): Promise<WebhookReply> {
    let authorized: boolean | 'unconfigured';
    try {
      authorized = await this.rtdnAuthorized(authorization, token);
    } catch (error) {
      this.logger.error(
        { err: (error as Error).message },
        'RTDN OIDC anahtarları alınamadı',
      );
      return { status: 503, body: UNAVAILABLE };
    }
    if (authorized === 'unconfigured') {
      this.logger.error(
        'RTDN doğrulaması tanımlı değil (GOOGLE_RTDN_AUDIENCE ya da GOOGLE_RTDN_TOKEN).',
      );
      return { status: 503, body: UNAVAILABLE };
    }
    if (!authorized) {
      // Pub/Sub reddedileni yeniden dener; neden görünsün diye logla
      // (token/başlık değeri yazılmaz).
      this.logger.warn(
        {
          hasBearer: /^Bearer /i.test(authorization ?? ''),
          hasToken: typeof token === 'string',
        },
        'RTDN reddedildi: OIDC ya da token uyuşmadı',
      );
      return { status: 401, body: err('Yetkisiz.', 'forbidden') };
    }

    const message = (raw as { message?: { data?: unknown } } | null)?.message;
    let note: Record<string, unknown>;
    try {
      note = JSON.parse(
        Buffer.from(
          typeof message?.data === 'string' ? message.data : '',
          'base64',
        ).toString('utf8'),
      ) as Record<string, unknown>;
    } catch {
      // Bozuk mesaj yeniden denenirse de bozuk: kabul et, logla.
      this.logger.warn('RTDN mesajı çözülemedi');
      return { status: 204, body: null };
    }
    if (note.packageName !== this.play.packageName) {
      this.logger.warn(`RTDN başka paket için: ${String(note.packageName)}`);
      return { status: 204, body: null };
    }
    const sub = note.subscriptionNotification as
      Record<string, unknown> | undefined;
    const voided = note.voidedPurchaseNotification as
      Record<string, unknown> | undefined;
    const purchaseToken = sub?.purchaseToken ?? voided?.purchaseToken;
    if (typeof purchaseToken !== 'string') {
      if (note.testNotification)
        this.logger.log('Google RTDN test bildirimi alındı');
      return { status: 204, body: null }; // testNotification, tek seferlik ürün
    }
    // 12 = SUBSCRIPTION_REVOKED; voided = iade.
    const revoked = Boolean(voided) || sub?.notificationType === 12;

    let body: Record<string, unknown> | null;
    try {
      body = await this.play.subscription(purchaseToken);
    } catch (error) {
      if (error instanceof BillingConfigError) {
        this.logger.error(`Google abonelik ayarı eksik: ${error.message}`);
      } else {
        this.logger.error(
          { err: (error as Error).message },
          'RTDN: Play Developer API başarısız; Pub/Sub yeniden deneyecek',
        );
      }
      return { status: 503, body: UNAVAILABLE };
    }
    if (!body) return { status: 204, body: null };
    const purchase = fromGooglePurchase(purchaseToken, body, { revoked });
    await this.applyNotification(
      purchase,
      `Google RTDN ${typeof sub?.notificationType === 'number' ? sub.notificationType : 'voided'}`,
    );
    if (!revoked) await this.acknowledgeQuietly(body, purchaseToken);
    return { status: 204, body: null };
  }
}

function timingSafeEqualText(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  if (x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}
