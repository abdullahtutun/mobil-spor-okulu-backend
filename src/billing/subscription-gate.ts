import type { PoolClient } from 'pg';
import type { Envelope } from '../accounts/accounts.repository';

/**
 * Davet / auth hesabı / parola değişikliği gibi geri alınamayan adımlardan
 * ÖNCE sorulur (0012): asıl sınır veritabanının trigger'larıdır, bu yalnızca
 * e-posta gitmeden ya da hesap açılmadan reddetmek için. Çağıranın rolüyle
 * (`withUser`) çalıştırılır. `null` = devam.
 */
export async function callerWriteError(
  c: PoolClient,
): Promise<Envelope | null> {
  const { rows } = await c.query<{ r: Envelope | null }>(
    'select public.subscription_caller_write_error() as r',
  );
  return rows[0]?.r ?? null;
}

/** Yeni sporcu için: salt okunur mu, paket sınırı dolu mu. */
export async function athleteCapacityError(
  c: PoolClient,
): Promise<Envelope | null> {
  const { rows } = await c.query<{ r: Envelope | null }>(
    'select public.subscription_athlete_capacity_error() as r',
  );
  return rows[0]?.r ?? null;
}
