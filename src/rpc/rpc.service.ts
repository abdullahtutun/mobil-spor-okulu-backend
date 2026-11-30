import { HttpStatus, Injectable } from '@nestjs/common';
import type { RequestAuth } from '../auth/request/jwt-verifier.service';
import { ApiException } from '../common/errors/api-error';
import {
  isPgError,
  pgErrorToApiException,
} from '../common/errors/pg-error.mapper';
import {
  DbContextService,
  type DbRequestContext,
} from '../db/db-context.service';
import { allowEntry } from './rpc-allowlist';
import { buildCallSql, matchSignature } from './rpc-call';
import { RpcCatalog } from './rpc-catalog.service';

/**
 * `POST /rpc/:name`'in işi: allow-list → imza → isteğin rolüyle tek
 * transaction'da çağrı → PostgREST'in döndürdüğü JSON.
 */
@Injectable()
export class RpcService {
  constructor(
    private readonly catalog: RpcCatalog,
    private readonly db: DbContextService,
  ) {}

  async call(name: string, body: unknown, auth: RequestAuth): Promise<unknown> {
    const args = argsOf(body);
    const keys = Object.keys(args);

    // Allow-list'te olmayan fonksiyon, veritabanında olsa da "yok"tur.
    const entry = allowEntry(name);
    if (!entry) throw notFound(name, keys);

    // Rol kapısı: veritabanının EXECUTE yetkisiyle aynı cevabı verir
    // (oturumsuz 401, oturumlu 403 — PostgREST'in 42501 eşlemesi).
    if (!entry.callers.includes(auth.role)) {
      throw ApiException.of(
        auth.role === 'anon' ? HttpStatus.UNAUTHORIZED : HttpStatus.FORBIDDEN,
        '42501',
        `permission denied for function ${name}`,
        { details: null, hint: null },
      );
    }

    const { match, ambiguous } = matchSignature(this.catalog.find(name), keys);
    if (ambiguous) {
      throw ApiException.of(
        HttpStatus.AMBIGUOUS,
        'PGRST203',
        `Could not choose the best candidate function between overloads of public.${name}`,
        { details: null, hint: null },
      );
    }
    if (!match) throw notFound(name, keys);

    const sql = buildCallSql(match, keys);
    const values = keys.length > 0 ? [JSON.stringify(args)] : [];
    try {
      return await this.db.run(
        { role: auth.role, claims: auth.claims },
        async (client) => {
          const { rows } = await client.query<{ result: unknown }>(sql, values);
          return rows[0]?.result ?? null;
        },
      );
    } catch (error) {
      if (isPgError(error)) {
        const envelope = subscriptionEnvelope(error.code, error.message);
        if (envelope) return envelope;
        throw pgErrorToApiException(error, auth.role === 'authenticated');
      }
      throw error;
    }
  }

  /**
   * Sunucu içinden, PostgREST'in kurallarıyla çağrı (ex Edge Function'ın
   * `supabase.rpc(name, params)`'ı): allow-list'e bakmaz; ad
   * `RPC_ALLOWLIST` ya da `SERVER_RPCS`'te olmalı (imzası açılışta okunur).
   * `undefined` değerli anahtarlar gönderilmemiş sayılır (JSON.stringify
   * gibi). Uyan imza yoksa `ServerRpcNotFoundError`; SQL hatası olduğu gibi
   * (`PgError`) fırlar. Tek transaction, verilen rol ve claims.
   */
  async callAs(
    context: DbRequestContext,
    name: string,
    params: Record<string, unknown>,
  ): Promise<unknown> {
    const args = Object.fromEntries(
      Object.entries(params).filter(([, v]) => v !== undefined),
    );
    const keys = Object.keys(args);
    const { match, ambiguous } = matchSignature(this.catalog.find(name), keys);
    if (!match || ambiguous) throw new ServerRpcNotFoundError(name, keys);
    const sql = buildCallSql(match, keys);
    const values = keys.length > 0 ? [JSON.stringify(args)] : [];
    return this.db.run(context, async (client) => {
      const { rows } = await client.query<{ result: unknown }>(sql, values);
      return rows[0]?.result ?? null;
    });
  }
}

/**
 * `callAs`'ın "imza yok" hatası: PostgREST'in PGRST202 metniyle. Edge
 * Function'lar bu metni `error.message` olarak görüyordu.
 */
export class ServerRpcNotFoundError extends Error {
  constructor(name: string, keys: readonly string[]) {
    super(notFound(name, keys).message);
    this.name = 'ServerRpcNotFoundError';
  }
}

/**
 * Gövde: parametre adları → değerler. Boş gövde parametresiz çağrıdır.
 * Nesne olmayan gövde (dizi, metin) PostgREST'te de 400'dür.
 */
function argsOf(body: unknown): Record<string, unknown> {
  if (body === undefined || body === null) return {};
  if (typeof body !== 'object' || Array.isArray(body)) {
    throw ApiException.of(
      HttpStatus.BAD_REQUEST,
      'PGRST102',
      'RPC gövdesi parametre adlarından oluşan bir JSON nesnesi olmalı.',
      { details: null, hint: null },
    );
  }
  return body as Record<string, unknown>;
}

/** PostgREST'in "fonksiyon şema önbelleğinde yok" cevabı (404 PGRST202). */
function notFound(name: string, keys: readonly string[]): ApiException {
  const params = [...keys].sort().join(', ');
  return ApiException.of(
    HttpStatus.NOT_FOUND,
    'PGRST202',
    `Could not find the function public.${name}(${params}) in the schema cache`,
    {
      details: `Searched for the function public.${name} with parameters ${params || '(none)'}, but no matches were found in the schema cache.`,
      hint: null,
    },
  );
}

/**
 * 0012'nin abonelik trigger'ları (MS402 salt okunur, MS403 sporcu sınırı)
 * exception bloğu olmayan bir RPC'den yükselirse: istemci bunu da öbür
 * RPC'ler gibi zarf olarak görsün (`RpcEnvelope` → `RpcErrorCode`).
 */
export function subscriptionEnvelope(
  code: string | undefined,
  message: string,
): Record<string, unknown> | null {
  const mapped =
    code === 'MS402'
      ? 'subscription_required'
      : code === 'MS403'
        ? 'plan_limit'
        : null;
  if (!mapped) return null;
  return {
    success: false,
    code: mapped,
    message,
    data: null,
    error: message,
  };
}
