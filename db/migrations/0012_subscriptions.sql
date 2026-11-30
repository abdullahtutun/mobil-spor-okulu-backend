-- migrate:up
-- =============================================================================
-- 0012 — Ücretli abonelik (Mobil Spor Okulu, mağaza içi satın alma)
-- =============================================================================
-- Yalnızca brand = 'public' VE is_self_service olan okullar faturalanır;
-- diğerleri (Dev Adım, sözleşmeli kurulumlar) her zaman `exempt`: sınırsız,
-- yazılabilir. Sözleşme: docs/api/billing.md.
--
-- Paketler (her pakette bütün özellikler, şube sınırı yok; tek sınır canlı
-- sporcu sayısı = athletes.is_deleted is not true):
--   trial 250 (14 gün, kart yok) · baslangic 40 · standart 100 ·
--   profesyonel 250 · kurumsal 600 · enterprise (elle; athlete_limit sütunu,
--   null = sınırsız).
-- Durumlar: trialing | active | grace | expired | exempt.
--
-- Etkin durum her okumada HESAPLANIR (billing_effective_status, now()'a
-- göre); günlük iş (expire_subscriptions) yalnızca saklanan durumu ve eski
-- schools.subscription_status sütununu güncel tutar. Yani iş bir gün
-- çalışmasa da süresi biten okul salt okunur olur.
--
-- Süresi dolmuş okul SALT OKUNUR: okulun iş tablolarına `authenticated`
-- isteğinden gelen her yazım backend_subscription_1_writable trigger'ında
-- SQLSTATE MS402 ile durur; app_sqlstate_code bunu 'subscription_required'
-- yapar (exception bloklu RPC'ler zarf döner, bloksuzları API'nin RPC
-- kapısı zarfa çevirir). Muaf: veli (rol 8), service_role (hesap silme,
-- online ön kayıt), postgres (cron, SQL editörü), okulun kendi satırı
-- (delete_school), kendi profil satırının güncellenmesi (gizlilik onayı),
-- push token'ları, bildirimler, ön kayıt bağlantısı (ilk okumada üretilir).
--
-- Sporcu sınırı: backend_subscription_2_athlete_limit (athletes BEFORE
-- INSERT) okul başına advisory lock altında sayar; SQLSTATE MS403 →
-- 'plan_limit'. create_athlete ve convert_pre_registration (tekli, toplu)
-- aynı trigger'dan geçer.
--
-- Mağaza satın almaları billing_purchases'ta (mağaza + anahtar tekil:
-- Apple originalTransactionId, Google purchaseToken); bir anahtar tek
-- okula bağlanır, başka okul isterse 'conflict'. Yazan tek yol
-- billing_apply_purchase (yalnızca service_role; API'nin /billing uçları).
--
-- Yalnızca yeni backend'de: yorumlar `backend:` ile, trigger'lar `backend_`
-- ile başlar. Değiştirilen canlı nesneler (app_sqlstate_code,
-- get_session_data, site_leads kısıtları, expire_trials_job) Supabase'e
-- hiç gitmeyecek; parmak izleri test/schema.e2e-spec.ts'te
-- AFTER_CUTOVER_FINGERPRINT'e alındı.
-- =============================================================================

-- ------------------------------------------------------------------ tablolar

create table public.school_subscriptions (
  school_id              uuid primary key references public.schools(id) on delete cascade,
  plan                   text not null default 'trial'
    constraint school_subscriptions_plan_check
    check (plan in ('trial', 'baslangic', 'standart', 'profesyonel', 'kurumsal', 'enterprise')),
  status                 text not null default 'trialing'
    constraint school_subscriptions_status_check
    check (status in ('trialing', 'active', 'grace', 'expired', 'exempt')),
  -- Yalnızca plan = 'enterprise' için okunur; null = sınırsız.
  athlete_limit          integer
    constraint school_subscriptions_athlete_limit_check
    check (athlete_limit is null or athlete_limit > 0),
  trial_ends_at          timestamptz,
  current_period_ends_at timestamptz,
  grace_ends_at          timestamptz,
  store                  text
    constraint school_subscriptions_store_check
    check (store is null or store in ('app_store', 'play_store')),
  product_id             text,
  will_renew             boolean not null default false,
  purchase_id            uuid,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now()
);

comment on table public.school_subscriptions is
  'backend: Okulun aboneliği (paket, durum, dönem sonu). Yalnızca SECURITY DEFINER fonksiyonlar okur/yazar; istemci yetkisi yok. Enterprise: elle plan=''enterprise'', athlete_limit (null=sınırsız), current_period_ends_at (null=süresiz). Bkz. 0012_subscriptions.sql, docs/api/billing.md.';

create table public.billing_purchases (
  id            uuid primary key default gen_random_uuid(),
  store         text not null
    constraint billing_purchases_store_check check (store in ('app_store', 'play_store')),
  purchase_key  text not null
    constraint billing_purchases_key_check check (char_length(purchase_key) between 1 and 512),
  school_id     uuid not null references public.schools(id) on delete cascade,
  product_id    text not null,
  expires_at    timestamptz,
  grace_ends_at timestamptz,
  will_renew    boolean not null default false,
  revoked       boolean not null default false,
  environment   text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  constraint billing_purchases_store_key_unique unique (store, purchase_key)
);

comment on table public.billing_purchases is
  'backend: Mağaza satın almaları (Apple originalTransactionId / Google purchaseToken). Bir anahtar tek okula bağlıdır. Yalnızca billing_apply_purchase yazar.';

create index billing_purchases_school_idx on public.billing_purchases (school_id);

alter table public.school_subscriptions enable row level security;
alter table public.billing_purchases enable row level security;
-- site_leads gibi: istemci rollerine hiçbir yetki yok; service_role'ün
-- (Supabase varsayılanı) yetkisi kalır — tamamen sahibe kalan bir ACL,
-- pg_dump'tan geri yüklemede varsayılan yetkilerle yeniden açılırdı
-- (test/backup-restore.e2e-spec.ts).
revoke all on table public.school_subscriptions from public, anon, authenticated;
revoke all on table public.billing_purchases from public, anon, authenticated;
grant all on table public.school_subscriptions to service_role;
grant all on table public.billing_purchases to service_role;

create trigger school_subscriptions_set_updated_at
  before insert or update on public.school_subscriptions
  for each row execute function public.set_updated_at();
create trigger billing_purchases_set_updated_at
  before insert or update on public.billing_purchases
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------------ yardımcılar

create or replace function public.billing_plan_limit(p_plan text)
returns integer
language sql immutable
set search_path to 'public'
as $$
  select case p_plan
    when 'trial'       then 250
    when 'baslangic'   then 40
    when 'standart'    then 100
    when 'profesyonel' then 250
    when 'kurumsal'    then 600
    else null
  end;
$$;
comment on function public.billing_plan_limit(text) is
  'backend: Paketin sporcu sınırı (enterprise: null, school_subscriptions.athlete_limit okunur). Mağaza ürünleri ve docs/api/billing.md ile birlikte değişir.';

create or replace function public.billing_plan_of_product(p_product_id text)
returns text
language sql immutable
set search_path to 'public'
as $$
  select (regexp_match(coalesce(p_product_id, ''),
          '^mso_(baslangic|standart|profesyonel|kurumsal)_(monthly|yearly)$'))[1];
$$;
comment on function public.billing_plan_of_product(text) is
  'backend: Mağaza ürün kimliği (mso_<paket>_<monthly|yearly>) → paket; bilinmeyen ürün null.';

-- Mağaza yenilemesi bildirimden önce gecikebilir: mağaza grace vermediyse
-- yenilenecek bir abonelik için 3 gün bekleme (faturalama yeniden denemesi).
create or replace function public.billing_effective_status(
  p_plan text, p_status text, p_trial_ends_at timestamptz,
  p_period_ends_at timestamptz, p_grace_ends_at timestamptz,
  p_store text, p_will_renew boolean
) returns text
language sql stable
set search_path to 'public'
as $$
  select case
    when p_status = 'exempt' then 'exempt'
    when p_plan = 'trial' then
      case when coalesce(p_trial_ends_at, '-infinity') > now() then 'trialing' else 'expired' end
    when p_period_ends_at is null or p_period_ends_at > now() then 'active'
    when coalesce(p_grace_ends_at,
                  case when p_store is not null and p_will_renew
                       then p_period_ends_at + interval '3 days' end,
                  '-infinity') > now() then 'grace'
    else 'expired'
  end;
$$;
comment on function public.billing_effective_status(text, text, timestamptz, timestamptz, timestamptz, text, boolean) is
  'backend: Aboneliğin şu anki durumu (trialing/active/grace/expired/exempt). Tek tanım; okuma, yazım kapısı ve günlük iş bunu sorar.';

create or replace function public.school_is_billable(p_school_id uuid)
returns boolean
language sql stable security definer
set search_path to 'public'
as $$
  select coalesce((select s.brand = 'public' and s.is_self_service
                     from public.schools s where s.id = p_school_id), false);
$$;
comment on function public.school_is_billable(uuid) is
  'backend: Okul faturalanır mı (brand = public VE is_self_service). Değilse abonelik durumu exempt.';

-- Eski schools.subscription_status sütununu (get_session_data'nın
-- subscription_status anahtarı) yeni durumla eşler.
create or replace function public.billing_legacy_status(p_status text)
returns public.subscription_status_type
language sql immutable
set search_path to 'public'
as $$
  select (case p_status
    when 'trialing' then 'trial'
    when 'active'   then 'active'
    when 'exempt'   then 'active'
    when 'grace'    then 'past_due'
    else 'expired'
  end)::public.subscription_status_type;
$$;
comment on function public.billing_legacy_status(text) is
  'backend: Yeni abonelik durumu → eski schools.subscription_status değeri.';

-- get_subscription_status'un data'sı. Okul yoksa null.
create or replace function public.subscription_status_of(p_school_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
declare
  v_school   public.schools%rowtype;
  v_sub      public.school_subscriptions%rowtype;
  v_count    integer;
  v_status   text;
  v_limit    integer;
begin
  select * into v_school from public.schools where id = p_school_id;
  if not found then
    return null;
  end if;

  select count(*)::int into v_count
    from public.athletes a
   where a.school_id = p_school_id and a.is_deleted is not true;

  if not (v_school.brand = 'public' and v_school.is_self_service) then
    return jsonb_build_object(
      'plan', null, 'status', 'exempt', 'trial_ends_at', null,
      'current_period_ends_at', null, 'athlete_limit', null,
      'athlete_count', v_count, 'store', null, 'product_id', null,
      'will_renew', false);
  end if;

  select * into v_sub from public.school_subscriptions where school_id = p_school_id;
  if not found then
    v_sub.plan := 'trial';
    v_sub.status := 'trialing';
    v_sub.trial_ends_at := v_school.trial_ends_at;
    v_sub.will_renew := false;
  end if;

  v_status := public.billing_effective_status(
    v_sub.plan, v_sub.status, v_sub.trial_ends_at, v_sub.current_period_ends_at,
    v_sub.grace_ends_at, v_sub.store, v_sub.will_renew);
  v_limit := case
    when v_status = 'exempt' then null
    when v_sub.plan = 'enterprise' then v_sub.athlete_limit
    else public.billing_plan_limit(v_sub.plan)
  end;

  return jsonb_build_object(
    'plan', case when v_status = 'exempt' then null else v_sub.plan end,
    'status', v_status,
    'trial_ends_at', v_sub.trial_ends_at,
    'current_period_ends_at', v_sub.current_period_ends_at,
    'athlete_limit', v_limit,
    'athlete_count', v_count,
    'store', v_sub.store,
    'product_id', v_sub.product_id,
    'will_renew', coalesce(v_sub.will_renew, false) and v_status in ('active', 'grace'));
end;
$$;
comment on function public.subscription_status_of(uuid) is
  'backend: Okulun abonelik durumu (get_subscription_status''un data''sı). İç yardımcı; istemciye kapalı.';

-- Okula yazılabilir mi: null ya da app_err zarfı.
create or replace function public.subscription_write_error(p_school_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
declare
  v_state jsonb;
begin
  if p_school_id is null or not public.school_is_billable(p_school_id) then
    return null;
  end if;
  v_state := public.subscription_status_of(p_school_id);
  if v_state is null or v_state->>'status' <> 'expired' then
    return null;
  end if;
  return public.app_err(
    'Aboneliğinizin süresi doldu. Devam etmek için bir paket seçin.',
    'subscription_required');
end;
$$;
comment on function public.subscription_write_error(uuid) is
  'backend: Süresi dolmuş faturalı okul için subscription_required zarfı, değilse null. İç yardımcı.';

-- Çağıranın okulu yeni bir sporcu alabilir mi (önce yazılabilirlik, sonra
-- sınır). Ön kayıt aktarımı velilere davet gitmeden ÖNCE sorar; asıl
-- denetim trigger'dadır (kilit altında).
create or replace function public.subscription_athlete_capacity_error()
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
declare
  v_school uuid := public.get_user_school_id();
  v_err    jsonb;
  v_state  jsonb;
begin
  if v_school is null then
    return null;
  end if;
  v_err := public.subscription_write_error(v_school);
  if v_err is not null then
    return v_err;
  end if;
  v_state := public.subscription_status_of(v_school);
  if v_state->>'athlete_limit' is not null
     and (v_state->>'athlete_count')::int >= (v_state->>'athlete_limit')::int then
    return public.app_err(
      format('Paketinizin sporcu sınırına (%s) ulaştınız. Daha üst bir pakete geçin.',
             v_state->>'athlete_limit'),
      'plan_limit');
  end if;
  return null;
end;
$$;
comment on function public.subscription_athlete_capacity_error() is
  'backend: Çağıranın okulu için subscription_required / plan_limit zarfı ya da null. API''nin ön kayıt aktarımı davetten önce sorar.';

-- Çağıranın okulu yazılabilir mi (hesap fonksiyonları auth kullanıcısı
-- açmadan / davet göndermeden önce sorar).
create or replace function public.subscription_caller_write_error()
returns jsonb
language sql stable security definer
set search_path to 'public'
as $$
  select case
    when public.get_user_role() = 8 then null
    else public.subscription_write_error(public.get_user_school_id())
  end;
$$;
comment on function public.subscription_caller_write_error() is
  'backend: Çağıranın okulu salt okunursa subscription_required zarfı, değilse null.';

-- ---------------------------------------------------------- yazım kapısı

create or replace function public.enforce_subscription_writable()
returns trigger
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_school uuid;
  v_err    jsonb;
begin
  if coalesce(auth.role(), '') = 'authenticated'
     and public.get_user_role() is distinct from 8
     -- Kendi profil satırı (gizlilik onayı, ad/telefon) her zaman.
     and not (tg_table_name = 'profiles' and tg_op = 'UPDATE' and to_jsonb(new)->>'id' = auth.uid()::text)
  then
    v_school := public.get_user_school_id();
    if v_school is not null
       and coalesce(current_setting('app.subscription_writable', true), '') <> v_school::text
    then
      v_err := public.subscription_write_error(v_school);
      if v_err is not null then
        raise exception using errcode = 'MS402', message = v_err->>'message';
      end if;
      -- Aynı transaction'daki sonraki satırlar yeniden sormasın.
      perform set_config('app.subscription_writable', v_school::text, true);
    end if;
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;
comment on function public.enforce_subscription_writable() is
  'backend: Süresi dolmuş faturalı okulun iş tablolarına authenticated yazımını MS402 (subscription_required) ile durdurur. Veli, service_role ve postgres muaf.';

do $$
declare
  t text;
begin
  foreach t in array array[
    'athletes', 'attendances', 'branches', 'classes', 'class_schedule_slots',
    'coach_class_links', 'branch_class_links', 'branch_discount_links',
    'branch_income_expense_item_links', 'branch_sport_links', 'customers',
    'direct_messages', 'discounts', 'financial_records', 'income_expense_items',
    'notification_announcements', 'parent_athlete_links', 'pre_registrations',
    'profile_branch_links', 'profile_permissions', 'profiles', 'sports',
    'transactions'
  ] loop
    execute format(
      'create trigger backend_subscription_1_writable
         before insert or update or delete on public.%I
         for each row execute function public.enforce_subscription_writable()', t);
  end loop;
end;
$$;

create or replace function public.enforce_athlete_limit()
returns trigger
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_state jsonb;
begin
  -- postgres (cron, SQL editörü, veri taşıma) muaf.
  if auth.role() is null or new.is_deleted is true then
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtext('athlete_limit:' || new.school_id::text));
  v_state := public.subscription_status_of(new.school_id);
  if v_state is not null
     and v_state->>'athlete_limit' is not null
     and (v_state->>'athlete_count')::int >= (v_state->>'athlete_limit')::int then
    raise exception using errcode = 'MS403', message = format(
      'Paketinizin sporcu sınırına (%s) ulaştınız. Daha üst bir pakete geçin.',
      v_state->>'athlete_limit');
  end if;
  return new;
end;
$$;
comment on function public.enforce_athlete_limit() is
  'backend: Yeni sporcu paketin sınırını aşıyorsa MS403 (plan_limit). Okul başına advisory lock.';

create trigger backend_subscription_2_athlete_limit
  before insert on public.athletes
  for each row execute function public.enforce_athlete_limit();

-- Canlı fonksiyon: iki yeni kod (MS402, MS403). Sırası önemli değil.
create or replace function public.app_sqlstate_code(p_sqlstate text)
returns text
language sql immutable
set search_path to 'public'
as $$
  select case
    when p_sqlstate in ('23505') then 'conflict'
    when p_sqlstate in ('23503') then 'conflict'
    when p_sqlstate in ('23502', '23514', '23P01') then 'validation'
    when p_sqlstate like '22%' then 'validation'
    when p_sqlstate = 'P0001' then 'validation'
    when p_sqlstate = '42501' then 'forbidden'
    when p_sqlstate = 'MS402' then 'subscription_required'
    when p_sqlstate = 'MS403' then 'plan_limit'
    else 'internal'
  end;
$$;

-- ------------------------------------------------------ deneme başlangıcı

create or replace function public.init_school_subscription()
returns trigger
language plpgsql security definer
set search_path to 'public'
as $$
begin
  insert into public.school_subscriptions (school_id, plan, status, trial_ends_at)
  values (new.id, 'trial', 'trialing', coalesce(new.trial_ends_at, now() + interval '14 days'))
  on conflict (school_id) do nothing;
  return new;
end;
$$;
comment on function public.init_school_subscription() is
  'backend: Yeni okul 14 günlük denemeyle (Profesyonel sınırları) başlar; trial_ends_at create_school''un yazdığı.';

create trigger backend_schools_subscription_init
  after insert on public.schools
  for each row execute function public.init_school_subscription();

-- Var olan okullar. Faturalı ve aboneliği süren (eski sütunda 'active')
-- okul elle verilmiş sayılır: enterprise, sınırsız, dönem sonu
-- subscription_ends_at. Diğer faturalı okullar: deneme bugünden 14 gün.
insert into public.school_subscriptions (school_id, plan, status, trial_ends_at, current_period_ends_at)
select s.id,
       case when s.brand = 'public' and s.is_self_service and s.subscription_status = 'active'
            then 'enterprise' else 'trial' end,
       case when s.brand = 'public' and s.is_self_service and s.subscription_status = 'active'
            then 'active' else 'trialing' end,
       case when s.brand = 'public' and s.is_self_service and s.subscription_status <> 'active'
            then now() + interval '14 days' else s.trial_ends_at end,
       case when s.brand = 'public' and s.is_self_service and s.subscription_status = 'active'
            then s.subscription_ends_at end
  from public.schools s
on conflict (school_id) do nothing;

update public.schools s
   set trial_starts_at = now(),
       trial_ends_at = now() + interval '14 days',
       subscription_status = 'trial'
 where s.brand = 'public' and s.is_self_service and s.subscription_status <> 'active';

-- ------------------------------------------------------------- okumalar

create or replace function public.get_subscription_status()
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
declare
  v_school uuid := public.get_user_school_id();
  v_role   integer := public.get_user_role();
begin
  if v_school is null or v_role is null or v_role = 8 then
    return public.app_err('Bu işlemi gerçekleştirmek için yetkiniz yok.', 'forbidden');
  end if;
  return public.app_ok(null, public.subscription_status_of(v_school));
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;
comment on function public.get_subscription_status() is
  'backend: Çağıranın okulunun aboneliği (okulun her personel rolü; veli değil). Bkz. docs/api/billing.md.';

revoke all on function public.get_subscription_status() from public, anon;
grant execute on function public.get_subscription_status() to authenticated, service_role;

-- get_session_data: school.subscription eklendi; subscription_status aynen.
create or replace function public.get_session_data()
returns jsonb
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_user_id uuid;
  v_payload json;
begin
  v_user_id := auth.uid();

  if v_user_id is null then
    return public.app_err('Kullanıcı girişi yapılmamış.', 'forbidden');
  end if;

  select json_build_object(
    'full_name', p.full_name,
    'role', r.name,
    'status', p.status,
    'privacy_notice_version', coalesce(p.privacy_notice_version, ''),
    'permissions', case when p.status = 'active'
                        then public.profile_permission_list(p.id)
                        else '{}'::text[] end,
    'school',
    case
      when s.id is null then null
      else json_build_object(
        'id', s.id,
        'name', s.name,
        'subscription_status', s.subscription_status,
        'subscription', (
          select jsonb_build_object(
                   'status', st->'status', 'plan', st->'plan',
                   'athlete_limit', st->'athlete_limit',
                   'trial_ends_at', st->'trial_ends_at',
                   'current_period_ends_at', st->'current_period_ends_at')
            from public.subscription_status_of(s.id) st),
        'is_self_service', s.is_self_service,
        'brand', s.brand,
        'branches',
        coalesce(
          (
            select json_agg(json_build_object('id', b.id, 'name', b.name)
                            order by b.name)
              from public.branches b
             where b.school_id = s.id
               and b.is_deleted is not true
               and (
                    public.is_school_wide_role(p.role_id)
                 or exists (
                      select 1
                        from public.profile_branch_links pbl
                       where pbl.branch_id  = b.id
                         and pbl.profile_id = p.id
                         and pbl.is_deleted is not true
                    )
               )
          ),
          '[]'::json
        )
      )
    end
  )
  into v_payload
  from public.profiles p
  left join public.roles   r on p.role_id   = r.id
  left join public.schools s on p.school_id = s.id
  where p.id = v_user_id
    and p.is_deleted is not true;

  if v_payload is null then
    return public.app_err('Kullanıcı profili bulunamadı.', 'not_found');
  end if;

  return public.app_ok(null, v_payload::jsonb);
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;

-- ---------------------------------------------------- mağaza satın alması

create or replace function public.billing_apply_purchase(
  p_school_id     uuid,
  p_store         text,
  p_purchase_key  text,
  p_product_id    text,
  p_expires_at    timestamptz,
  p_grace_ends_at timestamptz,
  p_will_renew    boolean,
  p_revoked       boolean,
  p_environment   text
) returns jsonb
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_plan     text := public.billing_plan_of_product(p_product_id);
  v_owner    uuid;
  v_id       uuid;
  v_sub      public.school_subscriptions%rowtype;
  v_current  text;
  v_period   timestamptz;
  v_renew    boolean := coalesce(p_will_renew, false) and not coalesce(p_revoked, false);
  v_status   text;
begin
  if p_store is null or p_store not in ('app_store', 'play_store') then
    return public.app_err('Mağaza geçersiz.', 'validation');
  end if;
  if coalesce(p_purchase_key, '') = '' then
    return public.app_err('Satın alma kimliği eksik.', 'validation');
  end if;
  if v_plan is null then
    return public.app_err('Bilinmeyen ürün.', 'validation');
  end if;
  if not exists (select 1 from public.schools
                  where id = p_school_id and is_deleted is not true) then
    return public.app_err('Okul bulunamadı.', 'not_found');
  end if;

  -- Aynı anahtar için eşzamanlı doğrulama/bildirim sıraya girer.
  perform pg_advisory_xact_lock(hashtext('billing:' || p_store || ':' || p_purchase_key));
  select school_id into v_owner from public.billing_purchases
   where store = p_store and purchase_key = p_purchase_key;
  if v_owner is not null and v_owner <> p_school_id then
    return public.app_err('Bu satın alma başka bir okula bağlı.', 'conflict');
  end if;

  v_period := case when coalesce(p_revoked, false)
                   then least(coalesce(p_expires_at, now()), now())
                   else p_expires_at end;

  insert into public.billing_purchases (
    store, purchase_key, school_id, product_id, expires_at, grace_ends_at,
    will_renew, revoked, environment
  ) values (
    p_store, p_purchase_key, p_school_id, p_product_id, v_period, p_grace_ends_at,
    v_renew, coalesce(p_revoked, false), p_environment
  )
  on conflict on constraint billing_purchases_store_key_unique do update
     set product_id = excluded.product_id, expires_at = excluded.expires_at,
         grace_ends_at = excluded.grace_ends_at, will_renew = excluded.will_renew,
         revoked = excluded.revoked, environment = excluded.environment
  returning id into v_id;

  if not public.school_is_billable(p_school_id) then
    return public.app_ok(null, public.subscription_status_of(p_school_id));
  end if;

  select * into v_sub from public.school_subscriptions
   where school_id = p_school_id for update;
  if not found then
    insert into public.school_subscriptions (school_id, trial_ends_at)
    select id, trial_ends_at from public.schools where id = p_school_id
    returning * into v_sub;
  end if;

  v_current := public.billing_effective_status(
    v_sub.plan, v_sub.status, v_sub.trial_ends_at, v_sub.current_period_ends_at,
    v_sub.grace_ends_at, v_sub.store, v_sub.will_renew);

  -- Bu satın alma okulun geçerli aboneliği olur mu? Elle verilmiş muafiyet
  -- ve süren enterprise'a dokunulmaz; başka bir mağaza aboneliği daha geç
  -- bitiyorsa o kalır (eski bir aboneliğin bildirimi yenisini ezmesin).
  if v_current = 'exempt'
     or (v_sub.plan = 'enterprise' and v_current in ('active', 'grace')) then
    return public.app_ok(null, public.subscription_status_of(p_school_id));
  end if;
  if v_sub.purchase_id is distinct from v_id
     and v_sub.plan <> 'trial'
     and v_current in ('active', 'grace')
     and coalesce(v_sub.current_period_ends_at, 'infinity') > coalesce(v_period, '-infinity') then
    return public.app_ok(null, public.subscription_status_of(p_school_id));
  end if;

  v_status := public.billing_effective_status(
    v_plan, 'active', null, v_period, p_grace_ends_at, p_store, v_renew);

  update public.school_subscriptions
     set plan = v_plan, status = v_status, current_period_ends_at = v_period,
         grace_ends_at = p_grace_ends_at, store = p_store, product_id = p_product_id,
         will_renew = v_renew, purchase_id = v_id, athlete_limit = null
   where school_id = p_school_id;

  update public.schools
     set subscription_status = public.billing_legacy_status(v_status),
         subscription_ends_at = v_period
   where id = p_school_id;

  return public.app_ok('Abonelik güncellendi.', public.subscription_status_of(p_school_id));
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;
comment on function public.billing_apply_purchase(uuid, text, text, text, timestamptz, timestamptz, boolean, boolean, text) is
  'backend: Doğrulanmış mağaza satın almasını okula bağlar ve aboneliği günceller. Yalnızca service_role (API /billing uçları). Anahtar başka okula bağlıysa conflict.';

-- Sunucudan gelen bildirimde okul: anahtarın bağlı olduğu okul.
create or replace function public.billing_purchase_school(p_store text, p_purchase_key text)
returns uuid
language sql stable security definer
set search_path to 'public'
as $$
  select school_id from public.billing_purchases
   where store = p_store and purchase_key = p_purchase_key;
$$;
comment on function public.billing_purchase_school(text, text) is
  'backend: Satın alma anahtarının bağlı olduğu okul (yoksa null). Yalnızca service_role.';

-- ------------------------------------------------------------ günlük iş

create or replace function public.expire_subscriptions()
returns integer
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_changed integer;
begin
  with computed as (
    select ss.school_id,
           public.billing_effective_status(
             ss.plan, ss.status, ss.trial_ends_at, ss.current_period_ends_at,
             ss.grace_ends_at, ss.store, ss.will_renew) as eff
      from public.school_subscriptions ss
      join public.schools s on s.id = ss.school_id
     where s.brand = 'public' and s.is_self_service and s.is_deleted is not true
  ), upd as (
    update public.school_subscriptions ss
       set status = c.eff
      from computed c
     where c.school_id = ss.school_id and ss.status is distinct from c.eff
    returning ss.school_id, ss.status
  )
  update public.schools s
     set subscription_status = public.billing_legacy_status(u.status)
    from upd u
   where s.id = u.school_id;
  get diagnostics v_changed = row_count;
  return v_changed;
end;
$$;
comment on function public.expire_subscriptions() is
  'backend: Günlük: denemesi/dönemi (ve bekleme süresi) biten faturalı okulların saklanan durumunu ve schools.subscription_status''u günceller. Yeniden çalıştırmak bir şey değiştirmez.';

-- ------------------------------------------------------------- yetkiler

revoke all on function public.billing_plan_limit(text) from public, anon, authenticated;
revoke all on function public.billing_plan_of_product(text) from public, anon, authenticated;
revoke all on function public.billing_effective_status(text, text, timestamptz, timestamptz, timestamptz, text, boolean) from public, anon, authenticated;
revoke all on function public.school_is_billable(uuid) from public, anon, authenticated;
revoke all on function public.billing_legacy_status(text) from public, anon, authenticated;
revoke all on function public.subscription_status_of(uuid) from public, anon, authenticated;
revoke all on function public.subscription_write_error(uuid) from public, anon, authenticated;
revoke all on function public.enforce_subscription_writable() from public, anon, authenticated, service_role;
revoke all on function public.enforce_athlete_limit() from public, anon, authenticated, service_role;
revoke all on function public.init_school_subscription() from public, anon, authenticated, service_role;
revoke all on function public.expire_subscriptions() from public, anon, authenticated, service_role;
revoke all on function public.billing_apply_purchase(uuid, text, text, text, timestamptz, timestamptz, boolean, boolean, text) from public, anon, authenticated;
revoke all on function public.billing_purchase_school(text, text) from public, anon, authenticated;
grant execute on function public.billing_apply_purchase(uuid, text, text, text, timestamptz, timestamptz, boolean, boolean, text) to service_role;
grant execute on function public.billing_purchase_school(text, text) to service_role;
grant execute on function public.subscription_status_of(uuid) to service_role;
-- API'nin hesap / aktarım servisleri çağıranın rolüyle sorar.
revoke all on function public.subscription_athlete_capacity_error() from public, anon;
grant execute on function public.subscription_athlete_capacity_error() to authenticated, service_role;
revoke all on function public.subscription_caller_write_error() from public, anon;
grant execute on function public.subscription_caller_write_error() to authenticated, service_role;

-- ------------------------------------------------------------------ cron

-- Panelden açılmış expire_trials_job yalnızca schools.subscription_status'a
-- bakıyordu; yerine expire_subscriptions (aynı saat).
select cron.unschedule('expire_trials_job')
 where exists (select 1 from cron.job where jobname = 'expire_trials_job');
select cron.schedule('backend_subscriptions_expire', '0 3 * * *',
  $$select public.expire_subscriptions()$$);

-- ------------------------------------------------------- site_leads (Fiyat al)

-- 600+ sporcu için kurumsal teklif. Okul adı zorunlu; sporcu sayısı
-- isteğe bağlı: aralıklardan biri ya da 1–100000 arası tam sayı (site /fiyat-al/).
alter table public.site_leads drop constraint site_leads_kind_check;
alter table public.site_leads add constraint site_leads_kind_check
  check (kind = any (array['demo', 'contact', 'enterprise_quote']));
alter table public.site_leads drop constraint site_leads_athlete_count_check;
alter table public.site_leads add constraint site_leads_athlete_count_check
  check (athlete_count is null
         or athlete_count = any (array['1-50', '51-150', '151-300', '300+'])
         or (kind = 'enterprise_quote'
             and case when athlete_count ~ '^[1-9][0-9]{0,5}$' then athlete_count::int <= 100000 else false end));
alter table public.site_leads add constraint site_leads_enterprise_quote_fields
  check (kind <> 'enterprise_quote' or school_name is not null);

-- migrate:down
alter table public.site_leads drop constraint if exists site_leads_enterprise_quote_fields;
delete from public.site_leads where kind = 'enterprise_quote';
update public.site_leads set athlete_count = null
 where athlete_count is not null
   and not (athlete_count = any (array['1-50', '51-150', '151-300', '300+']));
alter table public.site_leads drop constraint site_leads_athlete_count_check;
alter table public.site_leads add constraint site_leads_athlete_count_check
  check (athlete_count is null or athlete_count = any (array['1-50', '51-150', '151-300', '300+']));
alter table public.site_leads drop constraint site_leads_kind_check;
alter table public.site_leads add constraint site_leads_kind_check
  check (kind = any (array['demo', 'contact']));

select cron.unschedule('backend_subscriptions_expire')
 where exists (select 1 from cron.job where jobname = 'backend_subscriptions_expire');
select cron.schedule('expire_trials_job', '0 3 * * *', $$
    UPDATE public.schools
    SET subscription_status = 'expired'
    WHERE subscription_status = 'trial'
      AND trial_ends_at < now();
  $$);

do $$
declare
  t text;
begin
  for t in select c.relname from pg_trigger g join pg_class c on c.oid = g.tgrelid
            where g.tgname = 'backend_subscription_1_writable' loop
    execute format('drop trigger backend_subscription_1_writable on public.%I', t);
  end loop;
end;
$$;
drop trigger if exists backend_subscription_2_athlete_limit on public.athletes;
drop trigger if exists backend_schools_subscription_init on public.schools;

create or replace function public.app_sqlstate_code(p_sqlstate text)
returns text
language sql immutable
set search_path to 'public'
as $$
  select case
    when p_sqlstate in ('23505') then 'conflict'
    when p_sqlstate in ('23503') then 'conflict'
    when p_sqlstate in ('23502', '23514', '23P01') then 'validation'
    when p_sqlstate like '22%' then 'validation'
    when p_sqlstate = 'P0001' then 'validation'
    when p_sqlstate = '42501' then 'forbidden'
    else 'internal'
  end;
$$;

drop function if exists public.get_subscription_status();
drop function if exists public.expire_subscriptions();
drop function if exists public.billing_purchase_school(text, text);
drop function if exists public.billing_apply_purchase(uuid, text, text, text, timestamptz, timestamptz, boolean, boolean, text);
drop function if exists public.init_school_subscription();
drop function if exists public.enforce_athlete_limit();
drop function if exists public.enforce_subscription_writable();
drop function if exists public.subscription_caller_write_error();
drop function if exists public.subscription_athlete_capacity_error();
drop function if exists public.subscription_write_error(uuid);
-- get_session_data önceki tanımına dönmez: subscription anahtarı
-- subscription_status_of'u çağırır; önce eski gövde geri yüklenmeli
-- (0001_baseline.sql). Down yalnızca yerel geliştirme içindir.
drop table if exists public.billing_purchases;
drop table if exists public.school_subscriptions;
