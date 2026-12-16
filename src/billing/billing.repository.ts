import { Injectable } from '@nestjs/common';
import type { PoolClient } from 'pg';
import type { Envelope } from '../accounts/accounts.repository';
import type { NormalizedPurchase, Store } from './purchase';

/** Abonelik SQL'i (0012_subscriptions.sql); rol servis tarafından seçilir. */
@Injectable()
export class BillingRepository {
  /** Çağıranın okulu ve `school.manage` yetkisi (çağıranın rolüyle). */
  async caller(
    c: PoolClient,
  ): Promise<{ schoolId: string | null; canManage: boolean }> {
    const { rows } = await c.query<{ school: string | null; ok: boolean }>(
      `select public.get_user_school_id() as school,
              coalesce(public.has_permission('school.manage'), false) as ok`,
    );
    return {
      schoolId: rows[0]?.school ?? null,
      canManage: rows[0]?.ok === true,
    };
  }

  /** service_role. */
  async apply(
    c: PoolClient,
    schoolId: string,
    p: NormalizedPurchase,
  ): Promise<Envelope> {
    const { rows } = await c.query<{ r: Envelope }>(
      `select public.billing_apply_purchase(
                p_school_id => $1::uuid, p_store => $2::text, p_purchase_key => $3::text,
                p_product_id => $4::text, p_expires_at => $5::timestamptz,
                p_grace_ends_at => $6::timestamptz, p_will_renew => $7::boolean,
                p_revoked => $8::boolean, p_environment => $9::text) as r`,
      [
        schoolId,
        p.store,
        p.key,
        p.productId,
        p.expiresAt?.toISOString() ?? null,
        p.graceEndsAt?.toISOString() ?? null,
        p.willRenew,
        p.revoked,
        p.environment,
      ],
    );
    return rows[0].r;
  }

  /**
   * service_role: paket değişikliğinde yerini yenisine bırakan satın almayı
   * kapatır (iptal edilmiş gibi, şimdi biter). Yalnızca aynı okulun anahtarı;
   * başka okulun ya da bilinmeyen anahtar dokunulmadan kalır.
   */
  async supersede(
    c: PoolClient,
    schoolId: string,
    store: Store,
    key: string,
  ): Promise<void> {
    const { rows } = await c.query<{ product_id: string; environment: string | null }>(
      `select product_id, environment from public.billing_purchases
        where store = $1 and purchase_key = $2 and school_id = $3::uuid
          and not revoked`,
      [store, key, schoolId],
    );
    const old = rows[0];
    if (!old) return;
    await this.apply(c, schoolId, {
      store,
      key,
      productId: old.product_id,
      expiresAt: new Date(),
      graceEndsAt: null,
      willRenew: false,
      revoked: true,
      environment: old.environment,
      accountToken: null,
    });
  }

  /** service_role: anahtarın bağlı olduğu okul. */
  async purchaseSchool(
    c: PoolClient,
    store: Store,
    key: string,
  ): Promise<string | null> {
    const { rows } = await c.query<{ s: string | null }>(
      'select public.billing_purchase_school($1::text, $2::text) as s',
      [store, key],
    );
    return rows[0]?.s ?? null;
  }

  /** service_role: okul var mı (bildirimdeki hesap token'ı için). */
  async schoolExists(c: PoolClient, schoolId: string): Promise<boolean> {
    const { rows } = await c.query<{ ok: boolean }>(
      'select public.subscription_status_of($1::uuid) is not null as ok',
      [schoolId],
    );
    return rows[0]?.ok === true;
  }
}
