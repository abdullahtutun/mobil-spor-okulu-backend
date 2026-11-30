import { generateKeyPairSync } from 'node:crypto';
import type { INestApplication } from '@nestjs/common';
import { Client } from 'pg';
import request from 'supertest';
import type { App } from 'supertest/types';
import { APPLE_ROOTS } from '../src/billing/billing.service';
import { BILLING_FETCH } from '../src/billing/store-clients';
import { ATHLETES, SCHOOL_A, SCHOOL_B, USERS } from './fixtures/seed-ids';
import { createTestApp } from './support/app';
import { createAppleTestChain } from './support/apple-chain';
import { startTestDatabase, type TestDatabase } from './support/database';
import { supabaseUserToken } from './support/tokens';

interface Envelope {
  success: boolean;
  code: string;
  message: string | null;
  data: Record<string, unknown> | null;
}

const BUNDLE = 'com.abdullahtutun.mobilsporokulu';
const BRANCH_B1 = 'b0000000-0000-4000-8000-0000000000b1';
const CLASS_B1 = 'b0000000-0000-4000-8000-0000000000d1';
const DAY = 86_400_000;

/**
 * 0012 abonelik uçtan uca: gerçek Postgres + seed (okul A dev_adim = muaf,
 * okul B public + self-service = 14 günlük deneme). Mağazalar sahte:
 * `BILLING_FETCH` App Store Server API'yi, Google token/Play Developer API'yi
 * taklit eder; Apple JWS'leri openssl ile kurulan test zinciriyle imzalı
 * (`APPLE_ROOTS` = o zincirin kökü). Gerçek mağazaya hiç gidilmez.
 */
describe('Abonelik (0012, gerçek Postgres)', () => {
  let db: TestDatabase;
  let app: INestApplication<App>;
  let bare: INestApplication<App>; // mağaza ayarları boş
  let pg: Client;
  const chain = createAppleTestChain();
  const appleStatus = new Map<string, Record<string, unknown>>();
  const playSubs = new Map<string, Record<string, unknown>>();
  const acknowledged: string[] = [];

  const ec = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const rsa = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const APPLE_ENV = {
    APPLE_ISSUER_ID: 'issuer-test',
    APPLE_KEY_ID: 'KEYTEST123',
    APPLE_PRIVATE_KEY: ec.privateKey
      .export({ type: 'pkcs8', format: 'pem' })
      .toString(),
    GOOGLE_PLAY_SERVICE_ACCOUNT: JSON.stringify({
      client_email: 'play@test.iam.gserviceaccount.com',
      private_key: rsa.privateKey
        .export({ type: 'pkcs8', format: 'pem' })
        .toString(),
      token_uri: 'https://oauth2.test/token',
    }),
    GOOGLE_RTDN_TOKEN: 'rtdn-sirri',
  };

  const fakeFetch = (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input instanceof Request ? input.url : input);
    const json = (status: number, body: unknown) =>
      Promise.resolve(
        new Response(JSON.stringify(body), {
          status,
          headers: { 'content-type': 'application/json' },
        }),
      );
    if (url === 'https://oauth2.test/token') {
      return json(200, { access_token: 'g-token', expires_in: 3600 });
    }
    const apple = /\/inApps\/v1\/subscriptions\/([^/]+)$/.exec(url);
    if (apple) {
      const auth = new Headers(init?.headers).get('authorization') ?? '';
      if (!auth.startsWith('Bearer ')) return json(401, {});
      const body = appleStatus.get(decodeURIComponent(apple[1]));
      return body ? json(200, body) : json(404, {});
    }
    const ack =
      /\/purchases\/subscriptions\/[^/]+\/tokens\/([^/]+):acknowledge$/.exec(
        url,
      );
    if (ack) {
      acknowledged.push(decodeURIComponent(ack[1]));
      return json(200, {});
    }
    const play = /\/purchases\/subscriptionsv2\/tokens\/([^/]+)$/.exec(url);
    if (play) {
      const body = playSubs.get(decodeURIComponent(play[1]));
      return body ? json(200, body) : json(404, {});
    }
    return json(599, {});
  };

  const gm = supabaseUserToken(USERS.b.generalManager);
  const coach = supabaseUserToken(USERS.b.coach);
  const parentB = supabaseUserToken(USERS.b.parent);
  const gmA = supabaseUserToken(USERS.a.generalManager);

  const http = (a: INestApplication<App> = app) => request(a.getHttpServer());
  const rpc = async (name: string, token: string, body: object = {}) =>
    (
      await http()
        .post(`/rpc/${name}`)
        .set('Authorization', `Bearer ${token}`)
        .send(body)
        .expect(200)
    ).body as Envelope;
  const post = async (
    path: string,
    token: string,
    body: object,
    a: INestApplication<App> = app,
  ) =>
    (
      await http(a)
        .post(path)
        .set('Authorization', `Bearer ${token}`)
        .send(body)
        .expect(200)
    ).body as Envelope;

  const appleTx = (over: Record<string, unknown> = {}) => ({
    transactionId: '2000000000000001',
    originalTransactionId: '1000000000000001',
    bundleId: BUNDLE,
    productId: 'mso_standart_monthly',
    type: 'Auto-Renewable Subscription',
    purchaseDate: Date.now(),
    expiresDate: Date.now() + 30 * DAY,
    appAccountToken: SCHOOL_B,
    environment: 'Sandbox',
    ...over,
  });

  /** Test arası temiz başlangıç: okul B yeniden denemede. */
  const resetSchoolB = async () => {
    await pg.query(
      `update public.school_subscriptions
          set plan = 'trial', status = 'trialing', trial_ends_at = now() + interval '14 days',
              current_period_ends_at = null, grace_ends_at = null, store = null,
              product_id = null, will_renew = false, purchase_id = null, athlete_limit = null
        where school_id = $1`,
      [SCHOOL_B],
    );
    await pg.query('delete from public.billing_purchases');
  };

  beforeAll(async () => {
    db = await startTestDatabase({ seed: true });
    const configure = (b: import('@nestjs/testing').TestingModuleBuilder) =>
      b
        .overrideProvider(BILLING_FETCH)
        .useValue(fakeFetch)
        .overrideProvider(APPLE_ROOTS)
        .useValue([chain.rootPem]);
    bare = await createTestApp(db, {}, configure);
    app = await createTestApp(db, APPLE_ENV, configure);
    pg = new Client({ connectionString: db.url });
    await pg.connect();
  });

  afterAll(async () => {
    await pg?.end();
    await app?.close();
    await bare?.close();
    await db?.stop();
  });

  beforeEach(resetSchoolB);

  // ------------------------------------------------------------ durum

  describe('get_subscription_status / get_session_data', () => {
    it('public + self-service okul: deneme, Profesyonel sınırı (250)', async () => {
      const env = await rpc('get_subscription_status', gm);
      expect(env).toMatchObject({ success: true, code: 'ok' });
      expect(env.data).toMatchObject({
        plan: 'trial',
        status: 'trialing',
        athlete_limit: 250,
        athlete_count: 1,
        store: null,
        product_id: null,
        will_renew: false,
        current_period_ends_at: null,
      });
      const ends = Date.parse(String(env.data?.trial_ends_at));
      expect(ends).toBeGreaterThan(Date.now() + 13 * DAY);
    });

    it('eğitmen de okur; veli okuyamaz', async () => {
      expect((await rpc('get_subscription_status', coach)).success).toBe(true);
      expect(await rpc('get_subscription_status', parentB)).toMatchObject({
        success: false,
        code: 'forbidden',
      });
    });

    it('Dev Adım okulu muaf: sınırsız, plan yok', async () => {
      const env = await rpc('get_subscription_status', gmA);
      expect(env.data).toMatchObject({
        plan: null,
        status: 'exempt',
        athlete_limit: null,
      });
    });

    it('get_session_data: school.subscription eklendi, subscription_status duruyor', async () => {
      const env = await rpc('get_session_data', gm);
      const school = (env.data as { school: Record<string, unknown> }).school;
      expect(school.subscription_status).toBe('trial');
      expect(school.subscription).toMatchObject({
        status: 'trialing',
        plan: 'trial',
        athlete_limit: 250,
        current_period_ends_at: null,
      });
      expect(Object.keys(school.subscription as object).sort()).toEqual([
        'athlete_limit',
        'current_period_ends_at',
        'plan',
        'status',
        'trial_ends_at',
      ]);
    });

    it('yeni okul 14 günlük denemeyle açılır (create_school)', async () => {
      const { rows } = await pg.query<{ plan: string; status: string }>(
        `select plan, status from public.school_subscriptions where school_id = $1`,
        [SCHOOL_A],
      );
      expect(rows).toEqual([{ plan: 'trial', status: 'trialing' }]);
    });
  });

  // -------------------------------------------------------------- Apple

  describe('POST /billing/apple/verify', () => {
    const seedAppleStatus = (tx: Record<string, unknown>, renew = 1) =>
      appleStatus.set(String(tx.originalTransactionId), {
        data: [
          {
            subscriptionGroupIdentifier: 'mso_school_plan',
            lastTransactions: [
              {
                originalTransactionId: tx.originalTransactionId,
                status: 1,
                signedTransactionInfo: chain.sign(tx),
                signedRenewalInfo: chain.sign({
                  originalTransactionId: tx.originalTransactionId,
                  autoRenewStatus: renew,
                  autoRenewProductId: tx.productId,
                }),
              },
            ],
          },
        ],
      });

    it('doğrulanmış işlem paketi açar (Standart, 100 sporcu)', async () => {
      const tx = appleTx();
      seedAppleStatus(tx);
      const env = await post('/billing/apple/verify', gm, {
        signedTransaction: chain.sign(tx),
      });
      expect(env).toMatchObject({ success: true, code: 'ok' });
      expect(env.data).toMatchObject({
        plan: 'standart',
        status: 'active',
        athlete_limit: 100,
        store: 'app_store',
        product_id: 'mso_standart_monthly',
        will_renew: true,
      });
      const legacy = await pg.query<{ s: string }>(
        'select subscription_status::text as s from public.schools where id = $1',
        [SCHOOL_B],
      );
      expect(legacy.rows[0].s).toBe('active');
    });

    it('başka okula bağlı işlem: conflict', async () => {
      const tx = appleTx();
      seedAppleStatus(tx);
      await post('/billing/apple/verify', gm, {
        signedTransaction: chain.sign(tx),
      });
      // Okul A'nın genel müdürü aynı işlemi kendi okuluna bağlamak isterse:
      const txA = appleTx({ appAccountToken: SCHOOL_A });
      seedAppleStatus(txA);
      const env = await post('/billing/apple/verify', gmA, {
        signedTransaction: chain.sign(txA),
      });
      expect(env).toMatchObject({ success: false, code: 'conflict' });
    });

    it('appAccountToken başka okul / yok: validation; sabitlenmemiş kök: validation', async () => {
      for (const tx of [
        appleTx({ appAccountToken: SCHOOL_A }),
        appleTx({ appAccountToken: undefined }),
      ]) {
        expect(
          await post('/billing/apple/verify', gm, {
            signedTransaction: chain.sign(tx),
          }),
        ).toMatchObject({ success: false, code: 'validation' });
      }
      expect(
        await post('/billing/apple/verify', gm, {
          signedTransaction: chain.signWithForeignRoot(appleTx()),
        }),
      ).toMatchObject({ success: false, code: 'validation' });
      expect(
        await post('/billing/apple/verify', gm, {
          signedTransaction: chain.sign(appleTx({ bundleId: 'com.baska.app' })),
        }),
      ).toMatchObject({ success: false, code: 'validation' });
    });

    it('school.manage olmayan (eğitmen): forbidden', async () => {
      expect(
        await post('/billing/apple/verify', coach, {
          signedTransaction: chain.sign(appleTx()),
        }),
      ).toMatchObject({ success: false, code: 'forbidden' });
    });

    it('Apple ayarı yoksa internal, uygulama çalışır', async () => {
      const env = await post(
        '/billing/apple/verify',
        gm,
        { signedTransaction: chain.sign(appleTx()) },
        bare,
      );
      expect(env).toMatchObject({ success: false, code: 'internal' });
      expect((await rpc('get_subscription_status', gm)).success).toBe(true);
    });

    it('oturumsuz: forbidden zarfı', async () => {
      const res = await http()
        .post('/billing/apple/verify')
        .send({
          signedTransaction: chain.sign(appleTx()),
        });
      expect(res.body).toMatchObject({ success: false, code: 'forbidden' });
    });
  });

  describe('POST /billing/apple/notifications', () => {
    const notify = (type: string, tx: Record<string, unknown>, status = 1) =>
      http()
        .post('/billing/apple/notifications')
        .send({
          signedPayload: chain.sign({
            notificationType: type,
            notificationUUID: `n-${Math.random()}`,
            data: {
              bundleId: BUNDLE,
              environment: 'Sandbox',
              status,
              signedTransactionInfo: chain.sign(tx),
              signedRenewalInfo: chain.sign({
                originalTransactionId: tx.originalTransactionId,
                autoRenewStatus: 1,
              }),
            },
          }),
        });

    it("SUBSCRIBED → aktif (hesap token'ıyla bağlanır); REFUND → süresi dolmuş", async () => {
      await notify(
        'SUBSCRIBED',
        appleTx({ productId: 'mso_kurumsal_yearly' }),
      ).expect(200);
      let env = await rpc('get_subscription_status', gm);
      expect(env.data).toMatchObject({
        plan: 'kurumsal',
        status: 'active',
        athlete_limit: 600,
      });

      await notify(
        'REFUND',
        appleTx({
          productId: 'mso_kurumsal_yearly',
          revocationDate: Date.now(),
        }),
        5,
      ).expect(200);
      env = await rpc('get_subscription_status', gm);
      expect(env.data).toMatchObject({ status: 'expired', will_renew: false });
    });

    it('geçersiz imza: 400, hiçbir şey yazılmaz', async () => {
      await http()
        .post('/billing/apple/notifications')
        .send({ signedPayload: chain.signWithForeignRoot({ data: {} }) })
        .expect(400);
      const { rows } = await pg.query('select 1 from public.billing_purchases');
      expect(rows).toHaveLength(0);
    });
  });

  // ------------------------------------------------------------- Google

  describe('Google Play', () => {
    const playSub = (over: Record<string, unknown> = {}) => ({
      subscriptionState: 'SUBSCRIPTION_STATE_ACTIVE',
      acknowledgementState: 'ACKNOWLEDGEMENT_STATE_PENDING',
      externalAccountIdentifiers: { obfuscatedExternalAccountId: SCHOOL_B },
      lineItems: [
        {
          productId: 'mso_profesyonel_yearly',
          expiryTime: new Date(Date.now() + 365 * DAY).toISOString(),
          autoRenewingPlan: { autoRenewEnabled: true },
        },
      ],
      ...over,
    });

    it('verify: paket açılır, satın alma onaylanır (acknowledge)', async () => {
      playSubs.set('tok-1', playSub());
      const env = await post('/billing/google/verify', gm, {
        productId: 'mso_profesyonel_yearly',
        purchaseToken: 'tok-1',
      });
      expect(env.data).toMatchObject({
        plan: 'profesyonel',
        status: 'active',
        athlete_limit: 250,
        store: 'play_store',
        will_renew: true,
      });
      expect(acknowledged).toContain('tok-1');
    });

    it('verify: başka okulun hesap kimliği validation, bilinmeyen token validation', async () => {
      playSubs.set(
        'tok-2',
        playSub({
          externalAccountIdentifiers: { obfuscatedExternalAccountId: SCHOOL_A },
        }),
      );
      expect(
        await post('/billing/google/verify', gm, {
          productId: 'x',
          purchaseToken: 'tok-2',
        }),
      ).toMatchObject({ success: false, code: 'validation' });
      expect(
        await post('/billing/google/verify', gm, {
          productId: 'x',
          purchaseToken: 'yok',
        }),
      ).toMatchObject({ success: false, code: 'validation' });
    });

    it("RTDN: token'sız 401; geçerli bildirim durumu yeniden okur (EXPIRED)", async () => {
      playSubs.set('tok-3', playSub());
      await post('/billing/google/verify', gm, {
        productId: 'mso_profesyonel_yearly',
        purchaseToken: 'tok-3',
      });
      const message = {
        message: {
          messageId: '1',
          data: Buffer.from(
            JSON.stringify({
              version: '1.0',
              packageName: BUNDLE,
              subscriptionNotification: {
                notificationType: 13,
                purchaseToken: 'tok-3',
                subscriptionId: 'mso_profesyonel_yearly',
              },
            }),
          ).toString('base64'),
        },
        subscription: 'projects/x/subscriptions/y',
      };
      await http().post('/billing/google/rtdn').send(message).expect(401);

      playSubs.set(
        'tok-3',
        playSub({
          subscriptionState: 'SUBSCRIPTION_STATE_EXPIRED',
          lineItems: [
            {
              productId: 'mso_profesyonel_yearly',
              expiryTime: new Date(Date.now() - DAY).toISOString(),
              autoRenewingPlan: { autoRenewEnabled: false },
            },
          ],
        }),
      );
      await http()
        .post('/billing/google/rtdn?token=rtdn-sirri')
        .send(message)
        .expect(204);
      const env = await rpc('get_subscription_status', gm);
      expect(env.data).toMatchObject({ status: 'expired' });
    });

    it('RTDN ayarı yoksa 503', async () => {
      await http(bare).post('/billing/google/rtdn').send({}).expect(503);
    });
  });

  // ------------------------------------------------ salt okunur ve sınır

  describe('süresi dolmuş okul salt okunur', () => {
    const expire = () =>
      pg.query(
        `update public.school_subscriptions set trial_ends_at = now() - interval '1 day'
          where school_id = $1`,
        [SCHOOL_B],
      );

    it('yazan RPC subscription_required; okuma, oturum, gizlilik onayı, veli çalışır', async () => {
      await expire();
      const sport = await rpc('create_sport', gm, {
        p_name: 'Basketbol',
        p_school_id: SCHOOL_B,
        p_branch_ids: [BRANCH_B1],
      });
      expect(sport).toMatchObject({
        success: false,
        code: 'subscription_required',
        message:
          'Aboneliğinizin süresi doldu. Devam etmek için bir paket seçin.',
      });
      const status = await rpc('get_subscription_status', gm);
      expect(status.data).toMatchObject({ status: 'expired' });
      expect((await rpc('get_session_data', gm)).success).toBe(true);
      expect(
        (await rpc('acknowledge_privacy_notice', gm, { p_version: '2026-11' }))
          .success,
      ).toBe(true);
      expect(
        (
          await rpc('parent_set_consents', parentB, {
            p_athlete_id: ATHLETES.mina,
            p_photo: true,
          })
        ).success,
      ).toBe(true);
    });

    it('hesap/aktarım ön denetimi: subscription_required (veli muaf), plan_limit', async () => {
      const asUser = async (sub: string, sql: string) => {
        await pg.query('begin');
        try {
          await pg.query('set local role authenticated');
          await pg.query("select set_config('request.jwt.claims', $1, true)", [
            JSON.stringify({ sub, role: 'authenticated' }),
          ]);
          return (await pg.query<{ r: Envelope | null }>(sql)).rows[0].r;
        } finally {
          await pg.query('rollback');
        }
      };
      const writeErr = 'select public.subscription_caller_write_error() as r';
      const capErr = 'select public.subscription_athlete_capacity_error() as r';
      expect(await asUser(USERS.b.generalManager, writeErr)).toBeNull();
      await expire();
      expect(await asUser(USERS.b.generalManager, writeErr)).toMatchObject({
        code: 'subscription_required',
      });
      expect(await asUser(USERS.b.generalManager, capErr)).toMatchObject({
        code: 'subscription_required',
      });
      expect(await asUser(USERS.b.parent, writeErr)).toBeNull();
      await resetSchoolB();
      await pg.query(
        `update public.school_subscriptions set plan = 'enterprise', athlete_limit = 1
          where school_id = $1`,
        [SCHOOL_B],
      );
      expect(await asUser(USERS.b.generalManager, capErr)).toMatchObject({
        code: 'plan_limit',
      });
    });

    it('günlük iş saklanan durumu ve eski sütunu günceller; ikinci çalıştırma bir şey değiştirmez', async () => {
      await expire();
      const first = await pg.query<{ n: number }>(
        'select public.expire_subscriptions() as n',
      );
      expect(first.rows[0].n).toBe(1);
      const again = await pg.query<{ n: number }>(
        'select public.expire_subscriptions() as n',
      );
      expect(again.rows[0].n).toBe(0);
      const { rows } = await pg.query<{ st: string; legacy: string }>(
        `select ss.status as st, s.subscription_status::text as legacy
           from public.school_subscriptions ss join public.schools s on s.id = ss.school_id
          where ss.school_id = $1`,
        [SCHOOL_B],
      );
      expect(rows).toEqual([{ st: 'expired', legacy: 'expired' }]);
      // Muaf okul işe girmez.
      const a = await pg.query<{ s: string }>(
        'select status as s from public.school_subscriptions where school_id = $1',
        [SCHOOL_A],
      );
      expect(a.rows[0].s).toBe('trialing');
    });

    it('mağaza dönemi bitti, yenilenecek: 3 gün bekleme (grace), sonra expired', async () => {
      await pg.query(
        `update public.school_subscriptions
            set plan = 'standart', store = 'app_store', will_renew = true,
                current_period_ends_at = now() - interval '1 day'
          where school_id = $1`,
        [SCHOOL_B],
      );
      expect((await rpc('get_subscription_status', gm)).data).toMatchObject({
        status: 'grace',
      });
      await pg.query(
        `update public.school_subscriptions set current_period_ends_at = now() - interval '4 days'
          where school_id = $1`,
        [SCHOOL_B],
      );
      expect((await rpc('get_subscription_status', gm)).data).toMatchObject({
        status: 'expired',
      });
    });
  });

  describe('sporcu sınırı', () => {
    const createAthlete = () =>
      rpc('create_athlete', gm, {
        p_branch_id: BRANCH_B1,
        p_gender: 'male',
        p_date_of_birth: '2017-05-05',
        p_approval_status: 'active',
        p_school_id: SCHOOL_B,
        p_class_id: CLASS_B1,
        p_full_name: `Deneme Sporcu ${Math.random()}`,
        p_parent_ids: [],
      });

    it('sınır doluysa plan_limit (sınırı söyler); enterprise elle sınırsız', async () => {
      const { rows } = await pg.query<{ n: number }>(
        'select count(*)::int as n from public.athletes where school_id = $1 and is_deleted is not true',
        [SCHOOL_B],
      );
      await pg.query(
        `update public.school_subscriptions
            set plan = 'enterprise', athlete_limit = $2, current_period_ends_at = null
          where school_id = $1`,
        [SCHOOL_B, rows[0].n],
      );
      expect(await createAthlete()).toMatchObject({
        success: false,
        code: 'plan_limit',
        message: `Paketinizin sporcu sınırına (${rows[0].n}) ulaştınız. Daha üst bir pakete geçin.`,
      });
      await pg.query(
        `update public.school_subscriptions set athlete_limit = null where school_id = $1`,
        [SCHOOL_B],
      );
      expect((await createAthlete()).success).toBe(true);
    });

    it('Dev Adım okulunda sınır yok', async () => {
      const env = await rpc('get_subscription_status', gmA);
      expect(env.data?.athlete_limit).toBeNull();
    });
  });
});
