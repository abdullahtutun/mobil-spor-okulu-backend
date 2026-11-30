import { createPublicKey, type JsonWebKey } from 'node:crypto';
import { Inject, Injectable } from '@nestjs/common';
import jwt from 'jsonwebtoken';
import { APP_CONFIG } from '../config/config.module';
import type { AppConfig } from '../config/env.schema';

/** Mağazalara giden HTTP (testlerde sahte). Varsayılan global `fetch`. */
export type BillingFetch = typeof fetch;
export const BILLING_FETCH = Symbol('BILLING_FETCH');

/** Ayar eksik: uç 'internal' döner, açıklayıcı log yazılır. */
export class BillingConfigError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'BillingConfigError';
  }
}

/** Mağaza geçici olarak cevap vermedi / beklenmeyen yanıt. */
export class StoreRequestError extends Error {
  constructor(
    message: string,
    readonly status: number | null = null,
  ) {
    super(message);
    this.name = 'StoreRequestError';
  }
}

const APPLE_BASE = {
  Production: 'https://api.storekit.itunes.apple.com',
  Sandbox: 'https://api.storekit-sandbox.itunes.apple.com',
} as const;

/** App Store Server API: abonelik durumları (Get All Subscription Statuses). */
@Injectable()
export class AppleServerApi {
  constructor(
    @Inject(APP_CONFIG) private readonly config: AppConfig,
    @Inject(BILLING_FETCH) private readonly http: BillingFetch,
  ) {}

  get configured(): boolean {
    return Boolean(
      this.config.APPLE_ISSUER_ID &&
      this.config.APPLE_KEY_ID &&
      this.config.APPLE_PRIVATE_KEY,
    );
  }

  private token(): string {
    if (!this.configured) {
      throw new BillingConfigError(
        'APPLE_ISSUER_ID / APPLE_KEY_ID / APPLE_PRIVATE_KEY tanımlı değil.',
      );
    }
    const now = Math.floor(Date.now() / 1000);
    return jwt.sign(
      {
        iss: this.config.APPLE_ISSUER_ID,
        iat: now,
        exp: now + 600,
        aud: 'appstoreconnect-v1',
        bid: this.config.APPLE_BUNDLE_ID,
      },
      this.config.APPLE_PRIVATE_KEY.replace(/\\n/g, '\n'),
      {
        algorithm: 'ES256',
        keyid: this.config.APPLE_KEY_ID,
        noTimestamp: true,
      },
    );
  }

  /** `GET /inApps/v1/subscriptions/{originalTransactionId}`. */
  async subscriptionStatuses(
    originalTransactionId: string,
    environment: string | null,
  ): Promise<Record<string, unknown>> {
    const base =
      environment === 'Sandbox' ? APPLE_BASE.Sandbox : APPLE_BASE.Production;
    const res = await this.http(
      `${base}/inApps/v1/subscriptions/${encodeURIComponent(originalTransactionId)}`,
      { headers: { Authorization: `Bearer ${this.token()}` } },
    );
    if (!res.ok) {
      throw new StoreRequestError(
        `App Store Server API ${res.status}`,
        res.status,
      );
    }
    return (await res.json()) as Record<string, unknown>;
  }
}

interface ServiceAccount {
  client_email: string;
  private_key: string;
  token_uri?: string;
}

const PLAY_BASE = 'https://androidpublisher.googleapis.com/androidpublisher/v3';

/** Google Play Developer API (subscriptionsv2.get, acknowledge). */
@Injectable()
export class GooglePlayApi {
  private cached: { token: string; until: number } | null = null;

  constructor(
    @Inject(APP_CONFIG) private readonly config: AppConfig,
    @Inject(BILLING_FETCH) private readonly http: BillingFetch,
  ) {}

  private account(): ServiceAccount {
    const raw = this.config.GOOGLE_PLAY_SERVICE_ACCOUNT;
    if (!raw) {
      throw new BillingConfigError(
        'GOOGLE_PLAY_SERVICE_ACCOUNT tanımlı değil.',
      );
    }
    try {
      const parsed = JSON.parse(raw) as ServiceAccount;
      if (parsed.client_email && parsed.private_key) return parsed;
    } catch {
      // aşağıda
    }
    throw new BillingConfigError('GOOGLE_PLAY_SERVICE_ACCOUNT geçersiz JSON.');
  }

  private async accessToken(): Promise<string> {
    if (this.cached && this.cached.until > Date.now()) return this.cached.token;
    const sa = this.account();
    const tokenUri = sa.token_uri ?? 'https://oauth2.googleapis.com/token';
    const now = Math.floor(Date.now() / 1000);
    const assertion = jwt.sign(
      {
        iss: sa.client_email,
        scope: 'https://www.googleapis.com/auth/androidpublisher',
        aud: tokenUri,
        iat: now,
        exp: now + 3600,
      },
      sa.private_key,
      { algorithm: 'RS256', noTimestamp: true },
    );
    const res = await this.http(tokenUri, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
        assertion,
      }).toString(),
    });
    if (!res.ok) {
      throw new StoreRequestError(`Google token ${res.status}`, res.status);
    }
    const body = (await res.json()) as {
      access_token?: string;
      expires_in?: number;
    };
    if (!body.access_token) throw new StoreRequestError('Google token yok');
    this.cached = {
      token: body.access_token,
      until: Date.now() + ((body.expires_in ?? 3600) - 120) * 1000,
    };
    return body.access_token;
  }

  get packageName(): string {
    return this.config.GOOGLE_PLAY_PACKAGE;
  }

  /** `null` = Play bu token'ı tanımıyor (404/410/400). */
  async subscription(
    purchaseToken: string,
  ): Promise<Record<string, unknown> | null> {
    const token = await this.accessToken();
    const res = await this.http(
      `${PLAY_BASE}/applications/${encodeURIComponent(this.packageName)}/purchases/subscriptionsv2/tokens/${encodeURIComponent(purchaseToken)}`,
      { headers: { Authorization: `Bearer ${token}` } },
    );
    if (res.status === 404 || res.status === 410 || res.status === 400) {
      return null;
    }
    if (!res.ok) {
      throw new StoreRequestError(
        `Play Developer API ${res.status}`,
        res.status,
      );
    }
    return (await res.json()) as Record<string, unknown>;
  }

  async acknowledge(
    subscriptionId: string,
    purchaseToken: string,
  ): Promise<void> {
    const token = await this.accessToken();
    const res = await this.http(
      `${PLAY_BASE}/applications/${encodeURIComponent(this.packageName)}/purchases/subscriptions/${encodeURIComponent(subscriptionId)}/tokens/${encodeURIComponent(purchaseToken)}:acknowledge`,
      {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${token}`,
          'Content-Type': 'application/json',
        },
        body: '{}',
      },
    );
    if (!res.ok) {
      throw new StoreRequestError(`Play acknowledge ${res.status}`, res.status);
    }
  }
}

const GOOGLE_CERTS = 'https://www.googleapis.com/oauth2/v3/certs';

/** Pub/Sub push'unun OIDC token'ı (Authorization: Bearer). */
@Injectable()
export class GoogleOidcVerifier {
  private keys: { byKid: Map<string, JsonWebKey>; until: number } | null = null;

  constructor(@Inject(BILLING_FETCH) private readonly http: BillingFetch) {}

  private async key(kid: string): Promise<JsonWebKey | undefined> {
    if (
      !this.keys ||
      this.keys.until < Date.now() ||
      !this.keys.byKid.has(kid)
    ) {
      const res = await this.http(GOOGLE_CERTS);
      if (!res.ok) throw new StoreRequestError(`Google certs ${res.status}`);
      const body = (await res.json()) as {
        keys?: (JsonWebKey & { kid?: string })[];
      };
      this.keys = {
        byKid: new Map(
          (body.keys ?? []).map((k) => [String(k.kid), k as JsonWebKey]),
        ),
        until: Date.now() + 3600_000,
      };
    }
    return this.keys.byKid.get(kid);
  }

  /** Geçerliyse true. */
  async verify(
    token: string,
    audience: string,
    email: string,
  ): Promise<boolean> {
    const decoded = jwt.decode(token, { complete: true });
    const kid = decoded?.header.kid;
    if (!kid) return false;
    const jwk = await this.key(kid);
    if (!jwk) return false;
    try {
      const payload = jwt.verify(
        token,
        createPublicKey({ key: jwk, format: 'jwk' }),
        {
          algorithms: ['RS256'],
          audience,
          issuer: ['https://accounts.google.com', 'accounts.google.com'],
        },
      ) as Record<string, unknown>;
      return (
        !email || (payload.email === email && payload.email_verified === true)
      );
    } catch {
      return false;
    }
  }
}
