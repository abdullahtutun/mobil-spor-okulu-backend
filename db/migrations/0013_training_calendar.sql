-- migrate:up
-- =============================================================================
-- 0013 — Antrenman takvimi ve resmî tatiller
-- =============================================================================
-- Yönetim uygulamasındaki "Takvim" sayfası: ayın günlerinde dersi olan
-- sınıflar ve resmî tatiller. Dersler ayrıca kaydedilmez; haftalık programdan
-- (class_schedule_slots) okunurken üretilir. Program değişince takvim de
-- değişir. Programın geçmişi tutulmadığı için geçmiş aylar da BUGÜNKÜ
-- programla gösterilir (get_daily_attendance ile aynı davranış).
--
-- Resmî tatilde ders yoktur. "Sınıf o gün ders yapıyor mu" sorusunun tek
-- cevabı class_meets_on'dur (AGENTS.md, yönetim); tatil kuralı oraya girer.
-- Böylece takvim, yoklama ekranı, ana sayfa, "yoklama alınmadı" hatırlatması
-- ve sabah özeti aynı cevabı verir. enqueue_attendance_reminders program
-- satırını doğrudan okuyordu; artık o da class_meets_on'a sorar.
--
-- class_start_time_on bilerek değişmedi: haftalık programın saatini söyler,
-- o gün ders yapıldığını değil. Uygulama çevrimdışı şablonu (aynı hafta
-- gününün kopyası) bu saate bakarak kurar; tatil gününün kopyası normal bir
-- günü "ders yok" göstermesin diye buna güvenir.
--
-- Yarım gün tatiller (2429 sayılı Kanun: 28 Ekim ve bayram arifeleri, 13.00'ten
-- itibaren): starts_at dolu. O saatten ÖNCE başlayan ders yapılır, o saatte
-- ve sonrasında başlayan yapılmaz. starts_at null = bütün gün.
--
-- Dini bayramlar Diyanet'in yayımladığı takvimden girilir; şu an 2026 ve 2027
-- yayımlı. **Yeni yıl yayımlanınca yeni bir migration ile eklenir**, tahminle
-- değil: yanlış bir tarih dersi ve hatırlatmayı sessizce düşürür. Sabit
-- tarihli tatiller 2050'ye kadar üretildi.
--
-- Okulun kendi kayıtları (school_calendar_events):
--   * closure — o günlerde ders yok (yarıyıl tatili, turnuva, salon arızası);
--     okulun, tek şubenin ya da tek sınıfın.
--   * open    — resmî tatilde ders VAR (tatilde çalışan okul).
-- closure her zaman kazanır: tatilde açık okul yine tek bir dersi iptal
-- edebilir. İkisi de class_meets_on'un içindedir.
--
-- Veliye "yarın ders yok" bildirimi (lesson_day_off): her akşam 18:00–21:30
-- (TRT) yarım saatte bir, ertesi gün programda olup yapılmayacak dersler.
-- Uzun bir arada her ders için tekrarlanmaz: ilk bildirim sonraki dersin
-- gününü söyler, o güne kadar susulur. Aynı gün yapılan iptal bildirilmez.
--
-- Yalnızca yeni backend'de: tablo ve get_training_calendar yorumları
-- `backend:` ile başlar. class_meets_on ve enqueue_attendance_reminders
-- değişti; parmak izleri test/schema.e2e-spec.ts AFTER_CUTOVER_FINGERPRINT.
-- =============================================================================

create table public.public_holidays (
  day        date not null,
  -- Uygulama adı bu koddan kendi dilinde yazar (PublicHolidayType).
  code       text not null,
  -- Uygulamanın tanımadığı bir kod için gösterilecek Türkçe ad.
  name       text not null,
  starts_at  time,
  -- Aynı güne iki tatil düşebilir (19 Mayıs 2027 = Kurban Bayramı 4. gün).
  constraint public_holidays_pkey primary key (day, code)
);

comment on table public.public_holidays is
  'backend: Türkiye resmî tatilleri (okuldan bağımsız). starts_at null = bütün gün, dolu = o saatten itibaren. Dini bayramlar Diyanet takvimi yayımlandıkça migration ile eklenir. İstemci doğrudan okumaz (get_training_calendar). Bkz. 0013_training_calendar.sql.';

alter table public.public_holidays enable row level security;
revoke all on table public.public_holidays from public, anon, authenticated;
grant all on table public.public_holidays to service_role;

insert into public.public_holidays (day, code, name, starts_at)
select make_date(y, h.month, h.day), h.code, h.name, h.starts_at
  from generate_series(2026, 2050) y
 cross join (values
   (1,   1, 'new_year',               'Yılbaşı',                                    null::time),
   (4,  23, 'national_sovereignty',   'Ulusal Egemenlik ve Çocuk Bayramı',          null),
   (5,   1, 'labour_day',             'Emek ve Dayanışma Günü',                     null),
   (5,  19, 'youth_and_sports',       'Atatürk''ü Anma, Gençlik ve Spor Bayramı',   null),
   (7,  15, 'democracy_unity',        'Demokrasi ve Millî Birlik Günü',             null),
   (8,  30, 'victory_day',            'Zafer Bayramı',                              null),
   (10, 28, 'republic_day_eve',       'Cumhuriyet Bayramı arifesi',                 time '13:00'),
   (10, 29, 'republic_day',           'Cumhuriyet Bayramı',                         null)
 ) as h(month, day, code, name, starts_at);

insert into public.public_holidays (day, code, name, starts_at)
select f.first_day + d.n,
       case when d.n < 0 then f.code || '_eve' else f.code end,
       case when d.n < 0 then f.name || ' arifesi' else f.name end,
       case when d.n < 0 then time '13:00' end
  from (values
   (date '2026-03-20', 3, 'ramadan_feast',   'Ramazan Bayramı'),
   (date '2026-05-27', 4, 'sacrifice_feast', 'Kurban Bayramı'),
   (date '2027-03-09', 3, 'ramadan_feast',   'Ramazan Bayramı'),
   (date '2027-05-16', 4, 'sacrifice_feast', 'Kurban Bayramı')
 ) as f(first_day, days, code, name)
 cross join lateral generate_series(-1, f.days - 1) as d(n);

-- ------------------------------------------------------- okulun kayıtları

create table public.school_calendar_events (
  id          uuid not null default gen_random_uuid(),
  school_id   uuid not null references public.schools (id) on delete cascade,
  kind        text not null,
  start_date  date not null,
  end_date    date not null,
  -- İkisi de null = bütün okul. Sınıfın şubesi sınıftan okunur.
  branch_id   uuid references public.branches (id) on delete cascade,
  class_id    uuid references public.classes (id) on delete cascade,
  title       text,
  created_by  uuid references public.profiles (id),
  is_deleted  boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint school_calendar_events_pkey primary key (id),
  constraint school_calendar_events_kind_check check (kind in ('closure', 'open')),
  constraint school_calendar_events_dates_check check (end_date >= start_date and end_date - start_date <= 366),
  constraint school_calendar_events_scope_check check (branch_id is null or class_id is null),
  constraint school_calendar_events_title_check check (title is null or length(title) between 1 and 80)
);

comment on table public.school_calendar_events is
  'backend: Okulun takvim kayıtları: closure = ders yok, open = resmî tatilde ders var. class_meets_on okur. İstemciye kapalı; save_/delete_calendar_event ve get_training_calendar.';

create index school_calendar_events_school_dates_idx
  on public.school_calendar_events (school_id, start_date, end_date)
  where not is_deleted;

create trigger school_calendar_events_set_updated_at
  before insert or update on public.school_calendar_events
  for each row execute function public.set_updated_at();
create trigger backend_subscription_1_writable
  before insert or update or delete on public.school_calendar_events
  for each row execute function public.enforce_subscription_writable();

alter table public.school_calendar_events enable row level security;
revoke all on table public.school_calendar_events from public, anon, authenticated;
grant all on table public.school_calendar_events to service_role;

create or replace function public.class_meets_on(p_class_id uuid, p_day date)
returns boolean
language sql stable security definer
set search_path to 'public'
as $$
  select exists (
    select 1
      from public.class_schedule_slots s
      join public.classes c on c.id = s.class_id
     where s.class_id = p_class_id
       and s.is_deleted is not true
       and s.weekday = extract(isodow from p_day)
       and not exists (
         select 1 from public.school_calendar_events e
          where e.school_id = c.school_id
            and not e.is_deleted
            and e.kind = 'closure'
            and p_day between e.start_date and e.end_date
            and (e.branch_id is null or e.branch_id = c.branch_id)
            and (e.class_id is null or e.class_id = c.id))
       and (
         not exists (
           select 1 from public.public_holidays h
            where h.day = p_day
              and (h.starts_at is null or s.start_time >= h.starts_at))
         or exists (
           select 1 from public.school_calendar_events e
            where e.school_id = c.school_id
              and not e.is_deleted
              and e.kind = 'open'
              and p_day between e.start_date and e.end_date
              and (e.branch_id is null or e.branch_id = c.branch_id)
              and (e.class_id is null or e.class_id = c.id)))
  );
$$;

comment on function public.class_meets_on(uuid, date) is
  'Sınıf o gün ders yapıyor mu: programında o hafta günü var, okulun iptali (closure) yok ve ders saati resmî tatile denk gelmiyor (ya da okul o tatilde açık). Bildirimler, get_daily_attendance ve takvimler aynı cevabı okur. Bkz. 0013_training_calendar.sql.';

-- Programdaki dersin neden yapılmadığı: {code, name}. Resmî tatilde code
-- tatilin kodu; okulun iptalinde 'closure', name başlığı (null olabilir).
-- Başlıklı iptal tatilden, tatil başlıksız iptalden daha açıklayıcıdır.
create function public.class_day_off_reason(p_class_id uuid, p_day date)
returns jsonb
language sql stable security definer
set search_path to 'public'
as $$
  select r.reason
    from (
      select jsonb_build_object('code', 'closure', 'name', e.title) as reason,
             case when e.title is null then 3 else 1 end as rank,
             e.created_at::text as tie
        from public.school_calendar_events e
        join public.classes c on c.id = p_class_id and c.school_id = e.school_id
       where not e.is_deleted
         and e.kind = 'closure'
         and p_day between e.start_date and e.end_date
         and (e.branch_id is null or e.branch_id = c.branch_id)
         and (e.class_id is null or e.class_id = c.id)
      union all
      select jsonb_build_object('code', h.code, 'name', h.name), 2, h.code
        from public.public_holidays h
       where h.day = p_day
    ) r
   order by r.rank, r.tie
   limit 1;
$$;

comment on function public.class_day_off_reason(uuid, date) is
  'backend: class_meets_on false iken nedeni ({code, name}). İç yardımcı; istemciye kapalı.';
revoke all on function public.class_day_off_reason(uuid, date) from public, anon, authenticated;
grant execute on function public.class_day_off_reason(uuid, date) to service_role;

-- Çağıran bu kapsamda kayıt açabilir/değiştirebilir mi: null ya da app_err.
-- Bütün okul yalnızca okul genelindeki rolün; şube ve sınıf, şubesi
-- çağıranın olanın.
create function public.calendar_event_scope_error(p_branch_id uuid, p_class_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
begin
  if public.get_user_school_id() is null or not public.has_permission('registration.manage') then
    return public.app_err('Takvimi düzenlemek için yetkiniz yok.', 'forbidden');
  end if;
  if p_class_id is not null then
    if not exists (
      select 1 from public.classes c
       where c.id = p_class_id
         and c.school_id = public.get_user_school_id()
         and public.is_class_visible(c.id)
         and public.has_branch_access(c.branch_id)
    ) then
      return public.app_err('Sınıf bulunamadı.', 'not_found');
    end if;
  elsif p_branch_id is not null then
    if not public.has_branch_access(p_branch_id) then
      return public.app_err('Şube bulunamadı.', 'not_found');
    end if;
  elsif not public.current_user_is_school_wide() then
    return public.app_err('Bütün okul için kayıt açamazsınız; şube ya da sınıf seçin.', 'forbidden');
  end if;
  return null;
end;
$$;

comment on function public.calendar_event_scope_error(uuid, uuid) is
  'backend: Takvim kaydının kapsam ve yetki denetimi. İç yardımcı; istemciye kapalı.';
revoke all on function public.calendar_event_scope_error(uuid, uuid) from public, anon, authenticated;
grant execute on function public.calendar_event_scope_error(uuid, uuid) to service_role;

create function public.save_calendar_event(
  p_kind       text,
  p_start_date date,
  p_end_date   date,
  p_branch_id  uuid default null,
  p_class_id   uuid default null,
  p_title      text default null,
  p_id         uuid default null
) returns jsonb
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_school_id uuid := public.get_user_school_id();
  v_title     text := nullif(btrim(p_title), '');
  v_row       public.school_calendar_events;
  v_err       jsonb;
  v_id        uuid;
begin
  v_err := public.calendar_event_scope_error(p_branch_id, p_class_id);
  if v_err is not null then
    return v_err;
  end if;
  if p_kind is null or p_kind not in ('closure', 'open') then
    return public.app_err('Geçersiz kayıt türü.', 'validation');
  end if;
  if p_branch_id is not null and p_class_id is not null then
    return public.app_err('Şube ya da sınıf seçin, ikisi birden olmaz.', 'validation');
  end if;
  if p_start_date is null or p_end_date is null or p_end_date < p_start_date then
    return public.app_err('Bitiş tarihi başlangıçtan önce olamaz.', 'validation');
  end if;
  if p_end_date - p_start_date > 366 then
    return public.app_err('Kayıt en çok bir yıl sürebilir.', 'validation');
  end if;
  if length(v_title) > 80 then
    return public.app_err('Açıklama en çok 80 karakter olabilir.', 'validation');
  end if;

  if p_id is not null then
    select * into v_row from public.school_calendar_events e
     where e.id = p_id and e.school_id = v_school_id and not e.is_deleted
     for update;
    -- Eski kapsamı da çağıranın olmalı: şube müdürü okulun tatilini kendi
    -- şubesine çeviremez.
    if v_row.id is null
       or public.calendar_event_scope_error(v_row.branch_id, v_row.class_id) is not null then
      return public.app_err('Kayıt bulunamadı.', 'not_found');
    end if;
  end if;

  if exists (
    select 1 from public.school_calendar_events e
     where e.school_id = v_school_id and not e.is_deleted
       and e.kind = p_kind
       and e.start_date = p_start_date and e.end_date = p_end_date
       and e.branch_id is not distinct from p_branch_id
       and e.class_id is not distinct from p_class_id
       and e.id is distinct from p_id
  ) then
    return public.app_err('Bu tarihler için aynı kayıt zaten var.', 'conflict');
  end if;

  if p_id is null then
    insert into public.school_calendar_events
      (school_id, kind, start_date, end_date, branch_id, class_id, title, created_by)
    values
      (v_school_id, p_kind, p_start_date, p_end_date, p_branch_id, p_class_id, v_title, auth.uid())
    returning id into v_id;
  else
    update public.school_calendar_events
       set kind = p_kind, start_date = p_start_date, end_date = p_end_date,
           branch_id = p_branch_id, class_id = p_class_id, title = v_title
     where id = p_id
    returning id into v_id;
  end if;
  return public.app_ok('Takvim güncellendi.', jsonb_build_object('id', v_id));
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;

comment on function public.save_calendar_event(text, date, date, uuid, uuid, text, uuid) is
  'backend: Takvim kaydı açar (p_id null) ya da değiştirir. registration.manage + kapsam (calendar_event_scope_error).';
revoke all on function public.save_calendar_event(text, date, date, uuid, uuid, text, uuid) from public, anon;
grant execute on function public.save_calendar_event(text, date, date, uuid, uuid, text, uuid) to authenticated, service_role;

create function public.delete_calendar_event(p_id uuid)
returns jsonb
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_row public.school_calendar_events;
begin
  if not public.has_permission('registration.manage') then
    return public.app_err('Takvimi düzenlemek için yetkiniz yok.', 'forbidden');
  end if;
  select * into v_row from public.school_calendar_events e
   where e.id = p_id and e.school_id = public.get_user_school_id() and not e.is_deleted
   for update;
  if v_row.id is null
     or public.calendar_event_scope_error(v_row.branch_id, v_row.class_id) is not null then
    return public.app_err('Kayıt bulunamadı.', 'not_found');
  end if;
  update public.school_calendar_events set is_deleted = true where id = p_id;
  return public.app_ok('Takvim kaydı silindi.');
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;

comment on function public.delete_calendar_event(uuid) is
  'backend: Takvim kaydını kapatır (soft delete); dersler geri gelir.';
revoke all on function public.delete_calendar_event(uuid) from public, anon;
grant execute on function public.delete_calendar_event(uuid) to authenticated, service_role;

create or replace function public.enqueue_attendance_reminders()
returns integer
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_grace    constant interval := interval '30 minutes';
  v_last_run constant time     := time '23:45';
  v_now      timestamp := public.app_local_now();
  v_today    date      := v_now::date;
  v_count    integer;
begin
  insert into public.notifications (school_id, recipient_id, type, params, dedupe_key)
  select c.school_id, l.profile_id, 'attendance_reminder',
         jsonb_build_object('class_id', c.id, 'class_name', c.name,
                            'date', v_today),
         'attendance_reminder:' || c.id || ':' || v_today
    from public.classes c
    join public.class_schedule_slots slot
      on slot.class_id = c.id
     and slot.is_deleted is not true
     and slot.weekday = extract(isodow from v_today)
    join public.schools s
      on s.id = c.school_id and s.is_deleted is not true
    join public.coach_class_links l
      on l.class_id = c.id and l.is_deleted is not true
    join public.profiles p
      on p.id = l.profile_id and p.is_deleted is not true and p.status = 'active'
   where public.is_class_visible(c.id)
     -- Tatilde ve iptalde ders yok, hatırlatma da yok.
     and public.class_meets_on(c.id, v_today)
     and exists (select 1 from public.athletes a
                  where a.class_id = c.id
                    and a.is_deleted is not true
                    and a.approval_status = 'active')
     and least(v_today + slot.start_time + v_grace,
               v_today + v_last_run) <= v_now
     and not exists (select 1 from public.attendances x
                      where x.class_id = c.id
                        and x.attendance_date = v_today
                        and x.is_deleted is not true)
  on conflict (recipient_id, dedupe_key) where dedupe_key is not null do nothing;

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- Yönetim takvimi. Yetki ve kapsam get_daily_attendance ile aynı:
-- attendance.take, okul oturumdan, sınıflar çağıranın şubelerinden. Doğum
-- günleri registration.view, vadeler finance.view ister; yetkisi olmayana boş
-- döner. Vadeler kişi adı taşımaz: gün ve şube başına sayı ve kalan tutar.
create function public.get_training_calendar(p_from date, p_to date)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
declare
  v_school_id   uuid := public.get_user_school_id();
  v_branches    uuid[];
  v_can_manage  boolean := public.has_permission('registration.manage');
  v_school_wide boolean := public.current_user_is_school_wide();
  v_holidays    jsonb;
  v_events      jsonb;
  v_classes     jsonb;
  v_lessons     jsonb;
  v_birthdays   jsonb := '[]'::jsonb;
  v_payments    jsonb := '[]'::jsonb;
begin
  if v_school_id is null or not public.has_permission('attendance.take') then
    return public.app_err('Takvimi görüntülemek için yetkiniz yok.', 'forbidden');
  end if;
  -- Ay görünümü en çok altı hafta ister.
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 62 then
    return public.app_err('Geçersiz tarih aralığı.', 'validation');
  end if;
  v_branches := array(select public.current_user_branch_ids());

  select coalesce(jsonb_agg(jsonb_build_object(
           'date',      h.day,
           'code',      h.code,
           'name',      h.name,
           'starts_at', to_char(h.starts_at, 'HH24:MI')
         ) order by h.day, h.starts_at nulls first, h.code), '[]'::jsonb)
    into v_holidays
    from public.public_holidays h
   where h.day between p_from and p_to;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id',          e.id,
           'kind',        e.kind,
           'start_date',  e.start_date,
           'end_date',    e.end_date,
           'branch_id',   e.branch_id,
           'branch_name', b.name,
           'class_id',    e.class_id,
           'class_name',  c.name,
           'title',       e.title,
           'can_edit',    v_can_manage and (v_school_wide or b.id is not null)
         ) order by e.start_date, e.created_at, e.id), '[]'::jsonb)
    into v_events
    from public.school_calendar_events e
    left join public.classes  c on c.id = e.class_id
    left join public.branches b on b.id = coalesce(e.branch_id, c.branch_id)
   where e.school_id = v_school_id
     and not e.is_deleted
     and e.start_date <= p_to and e.end_date >= p_from
     and (b.id is null or b.id = any(v_branches))
     and (e.class_id is null or public.is_class_visible(e.class_id));

  -- Filtrelerin ve kayıt formunun seçenekleri.
  select coalesce(jsonb_agg(jsonb_build_object(
           'id',          c.id,
           'name',        c.name,
           'branch_id',   c.branch_id,
           'branch_name', b.name,
           'coaches', coalesce((
             select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name)
                              order by p.full_name, p.id)
               from public.coach_class_links l
               join public.profiles p
                 on p.id = l.profile_id and p.is_deleted is not true and p.status = 'active'
              where l.class_id = c.id and l.is_deleted is not true), '[]'::jsonb)
         ) order by c.name, b.name, c.id), '[]'::jsonb)
    into v_classes
    from public.classes c
    join public.branches b on b.id = c.branch_id
   where c.school_id = v_school_id
     and c.branch_id = any(v_branches)
     and public.is_class_visible(c.id);

  select coalesce(jsonb_agg(jsonb_build_object(
           'date',        d.day::date,
           'class_id',    c.id,
           'class_name',  c.name,
           'branch_name', b.name,
           'sport_name',  sp.name,
           'start_time',  to_char(s.start_time, 'HH24:MI'),
           'is_taken',    t.class_id is not null
         ) order by d.day, s.start_time, c.name, b.name, c.id), '[]'::jsonb)
    into v_lessons
    from public.classes c
    join public.class_schedule_slots s
      on s.class_id = c.id and s.is_deleted is not true
    join generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') as d(day)
      on extract(isodow from d.day) = s.weekday
    left join public.branches b  on b.id  = c.branch_id
    left join public.sports   sp on sp.id = c.sport_id
    left join (
      select distinct a.class_id, a.attendance_date
        from public.attendances a
       where a.school_id = v_school_id
         and a.is_deleted is not true
         and a.attendance_date between p_from and p_to
    ) t on t.class_id = c.id and t.attendance_date = d.day::date
   where c.school_id = v_school_id
     and c.branch_id = any(v_branches)
     and public.is_class_visible(c.id)
     and public.class_meets_on(c.id, d.day::date);

  if public.has_permission('registration.view') then
    -- birthday_falls_on ile aynı kural (29 Şubat, artık olmayan yılda 28
    -- Şubat'ta); sporcu × gün çağırmak yerine ay-gün anahtarıyla eşlenir.
    with days as (
      select d::date as day, to_char(d, 'MM-DD') as md
        from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d
      union all
      select d::date, '02-29'
        from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d
       where to_char(d, 'MM-DD') = '02-28'
         and to_char(d + interval '1 day', 'MM-DD') = '03-01'
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'date',       d.day,
             'athlete_id', a.id,
             'name',       a.full_name,
             'age',        extract(year from d.day)::int - extract(year from a.date_of_birth)::int,
             'branch_id',  a.branch_id,
             'class_id',   a.class_id
           ) order by d.day, a.full_name, a.id), '[]'::jsonb)
      into v_birthdays
      from public.athletes a
      join days d on d.md = to_char(a.date_of_birth, 'MM-DD')
     where a.school_id = v_school_id
       and a.is_deleted is not true
       and a.approval_status = 'active'
       and a.branch_id = any(v_branches)
       and a.date_of_birth < d.day;
  end if;

  if public.has_permission('finance.view') then
    select coalesce(jsonb_agg(jsonb_build_object(
             'date',      o.expected_date,
             'branch_id', o.branch_id,
             'count',     o.cnt,
             'amount',    o.amount
           ) order by o.expected_date, o.branch_id), '[]'::jsonb)
      into v_payments
      from (
        select r.expected_date, r.branch_id, count(*) as cnt, sum(r.remaining) as amount
          from (
            select fr.expected_date, fr.branch_id,
                   fr.net_amount - coalesce((
                     select sum(t.amount) from public.transactions t
                      where t.record_id = fr.id and t.is_deleted is not true), 0) as remaining
              from public.financial_records fr
             where fr.school_id = v_school_id
               and fr.is_deleted is not true
               and fr.type in ('due', 'income')
               and fr.status in ('unpaid', 'partial')
               and fr.expected_date between p_from and p_to
               and fr.branch_id = any(v_branches)
          ) r
         where r.remaining > 0
         group by r.expected_date, r.branch_id
      ) o;
  end if;

  return public.app_ok(null, jsonb_build_object(
    'holidays', v_holidays, 'events', v_events, 'classes', v_classes,
    'lessons', v_lessons, 'birthdays', v_birthdays, 'payments', v_payments,
    'can_manage', v_can_manage,
    'can_manage_school', v_can_manage and v_school_wide));
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;

comment on function public.get_training_calendar(date, date) is
  'backend: Yönetim takvimi: tatiller, okulun kayıtları, class_meets_on''a göre dersler, doğum günleri (registration.view), vadeler (finance.view). attendance.take, çağıranın şubeleri. Bkz. 0013_training_calendar.sql.';

revoke all on function public.get_training_calendar(date, date) from public, anon;
grant execute on function public.get_training_calendar(date, date) to authenticated, service_role;

-- Veli takvimi: çocuğun sınıfının programındaki her ders, yapılmayacaksa
-- nedeniyle.
create function public.parent_get_calendar(p_athlete_id uuid, p_from date, p_to date)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $$
declare
  v_holidays jsonb;
  v_lessons  jsonb;
begin
  if auth.uid() is null or public.get_user_role() is distinct from 8 then
    return public.app_err('Bu bilgilere yalnızca veli hesabıyla erişilebilir.', 'forbidden');
  end if;
  if not public.parent_owns_athlete(p_athlete_id) then
    return public.app_err('Sporcu bulunamadı.', 'not_found');
  end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 62 then
    return public.app_err('Geçersiz tarih aralığı.', 'validation');
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'date', h.day, 'code', h.code, 'name', h.name,
           'starts_at', to_char(h.starts_at, 'HH24:MI')
         ) order by h.day, h.starts_at nulls first, h.code), '[]'::jsonb)
    into v_holidays
    from public.public_holidays h
   where h.day between p_from and p_to;

  select coalesce(jsonb_agg(jsonb_build_object(
           'date',       l.day,
           'start_time', to_char(l.start_time, 'HH24:MI'),
           'class_name', l.class_name,
           'is_held',    l.is_held,
           'off_reason', case when not l.is_held
                              then public.class_day_off_reason(l.class_id, l.day) end
         ) order by l.day, l.start_time, l.class_name), '[]'::jsonb)
    into v_lessons
    from (
      select d.day::date as day, s.start_time, c.id as class_id, c.name as class_name,
             public.class_meets_on(c.id, d.day::date) as is_held
        from public.athletes a
        join public.classes c on c.id = a.class_id
        join public.class_schedule_slots s
          on s.class_id = c.id and s.is_deleted is not true
        join generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') as d(day)
          on extract(isodow from d.day) = s.weekday
       where a.id = p_athlete_id
         and a.approval_status = 'active'
         and public.is_class_visible(c.id)
    ) l;

  return public.app_ok(null, jsonb_build_object('holidays', v_holidays, 'lessons', v_lessons));
exception when others then
  return public.app_err(sqlerrm, public.app_sqlstate_code(sqlstate));
end;
$$;

comment on function public.parent_get_calendar(uuid, date, date) is
  'backend: Velinin çocuğunun dersleri (yapılmayanlar nedeniyle) ve resmî tatiller; en çok 62 gün.';
revoke all on function public.parent_get_calendar(uuid, date, date) from public, anon;
grant execute on function public.parent_get_calendar(uuid, date, date) to authenticated, service_role;

-- ---------------------------------------------------- "yarın ders yok"

alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type in (
  'attendance_reminder', 'attendance_missing_summary', 'pre_registration_received',
  'registrations_expiring', 'payments_due', 'birthdays_today', 'birthdays_upcoming',
  'child_birthday_upcoming', 'announcement', 'direct_message', 'attendance_result',
  'payment_upcoming', 'payment_overdue', 'lesson_day_off'));

create function public.enqueue_lesson_day_off_notifications()
returns integer
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_day   date := public.app_local_date() + 1;
  v_count integer;
begin
  insert into public.notifications (school_id, recipient_id, type, params, dedupe_key)
  select o.school_id, r.profile_id, 'lesson_day_off',
         jsonb_build_object(
           'athlete_id',   a.id,
           'athlete_name', a.full_name,
           'class_id',     o.class_id,
           'class_name',   o.class_name,
           'date',         v_day,
           'reason_code',  o.reason->>'code',
           'reason_name',  o.reason->>'name',
           'next_date',    o.next_date,
           'sender_name',  o.school_name),
         'lesson_day_off:' || a.id || ':' || o.class_id || ':' || v_day
    from (
      select c.id as class_id, c.name as class_name, c.school_id, s.name as school_name,
             public.class_day_off_reason(c.id, v_day) as reason,
             (select min(d.day)::date
                from generate_series((v_day + 1)::timestamp, (v_day + 60)::timestamp, interval '1 day') as d(day)
               where public.class_meets_on(c.id, d.day::date)) as next_date
        from public.classes c
        join public.schools s on s.id = c.school_id and s.is_deleted is not true
        join public.class_schedule_slots slot
          on slot.class_id = c.id and slot.is_deleted is not true
         and slot.weekday = extract(isodow from v_day)
       where public.is_class_visible(c.id)
         and not public.class_meets_on(c.id, v_day)
    ) o
    join public.athletes a
      on a.class_id = o.class_id and a.school_id = o.school_id
     and a.is_deleted is not true and a.approval_status = 'active'
    cross join lateral public.direct_message_recipients(a.id) r
   -- Veliye zaten "sonraki ders" olarak daha ileri bir gün söylendiyse arada
   -- kalan dersler için yeniden yazılmaz. Tarihler yyyy-mm-dd metni olarak
   -- karşılaştırılır.
   where not exists (
     select 1 from public.notifications n
      where n.recipient_id = r.profile_id
        and n.type = 'lesson_day_off'
        and n.is_deleted is not true
        and n.params->>'athlete_id' = a.id::text
        and n.params->>'class_id' = o.class_id::text
        and n.params->>'date' < v_day::text
        and n.params->>'date' >= (v_day - 60)::text
        and coalesce(n.params->>'next_date', '9999') > v_day::text)
  on conflict (recipient_id, dedupe_key) where dedupe_key is not null do nothing;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

comment on function public.enqueue_lesson_day_off_notifications() is
  'backend: Yarın programda olup yapılmayacak dersler için velilere lesson_day_off. Tekrar çalıştırılabilir (dedupe_key). Cron: notifications_lesson_day_off.';
revoke all on function public.enqueue_lesson_day_off_notifications() from public, anon, authenticated;
grant execute on function public.enqueue_lesson_day_off_notifications() to service_role;

-- 15:00–18:30 UTC = 18:00–21:30 TRT. Tekrarlar, akşam girilen bir iptali de
-- yakalar.
select cron.schedule('notifications_lesson_day_off', '0,30 15-18 * * *',
  $$select public.enqueue_lesson_day_off_notifications()$$);

-- migrate:down
select cron.unschedule('notifications_lesson_day_off');
drop function if exists public.enqueue_lesson_day_off_notifications();
delete from public.notifications where type = 'lesson_day_off';
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type in (
  'attendance_reminder', 'attendance_missing_summary', 'pre_registration_received',
  'registrations_expiring', 'payments_due', 'birthdays_today', 'birthdays_upcoming',
  'child_birthday_upcoming', 'announcement', 'direct_message', 'attendance_result',
  'payment_upcoming', 'payment_overdue'));
drop function if exists public.parent_get_calendar(uuid, date, date);
drop function if exists public.get_training_calendar(date, date);
drop function if exists public.delete_calendar_event(uuid);
drop function if exists public.save_calendar_event(text, date, date, uuid, uuid, text, uuid);
drop function if exists public.calendar_event_scope_error(uuid, uuid);
drop function if exists public.class_day_off_reason(uuid, date);

create or replace function public.class_meets_on(p_class_id uuid, p_day date)
returns boolean
language sql stable security definer
set search_path to 'public'
as $$
  select exists (
    select 1 from public.class_schedule_slots s
     where s.class_id = p_class_id
       and s.is_deleted is not true
       and s.weekday = extract(isodow from p_day)
  );
$$;

comment on function public.class_meets_on(uuid, date) is
  'Sınıf o gün ders yapıyor mu: programında o hafta günü var mı. Bildirimler ve get_daily_attendance aynı cevabı okur. Bkz. 20261003_class_schedule_drop_inference.sql.';

-- enqueue_attendance_reminders geri alınmaz: class_meets_on eski hâline
-- dönünce ek koşul her zaman doğrudur.
drop table if exists public.school_calendar_events;
drop table if exists public.public_holidays;
