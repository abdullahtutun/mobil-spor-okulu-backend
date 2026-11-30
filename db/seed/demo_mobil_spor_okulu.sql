-- Mobil Spor Okulu demo okulu (brand = 'public') — mağaza incelemesi
-- (App Review / Play) ve ekran görüntüleri için. Dev Adım demosunun
-- (mobil_spor_okulu/supabase/seed/demo_dev_adim.sql) public markalı ikizi:
-- bir markanın hesabı yalnızca o markanın uygulamalarına girer, dolayısıyla
-- Dev Adım demo hesapları Mobil Spor Okulu uygulamalarında "şifre hatalı" der.
--
-- Bir kez çalıştırılır; okul zaten varsa durur. Geri almak için
-- demo_mobil_spor_okulu_remove.sql. Çalıştırma (sunucuda):
--   docker exec -i <db> psql -U postgres -d postgres -v ON_ERROR_STOP=1 < demo_mobil_spor_okulu.sql
--
-- Hesaplar (şifre hepsinde aynı: MobilDemo2026!):
--   demo.yonetici@mobilsporokulu.com   Selim Aydemir   genel müdür
--   demo.antrenor@mobilsporokulu.com   Okan Yurt       antrenör (futbol)
--   demo.antrenor2@mobilsporokulu.com  Derya Uslu      antrenör (basketbol, voleybol)
--   demo.veli@mobilsporokulu.com       Seda Karataş    veli (Zeynep ve Can)
--
-- Tarihler çalıştırıldığı güne göre (current_date): son 6 haftanın yoklaması,
-- önceki iki ayın ve bu ayın aidatları, önümüzdeki günlerde ön kayıt
-- görüşmeleri. Ekran görüntülerinden önce kaldırıp yeniden çalıştırın.
-- Okul self-service: abonelik ekranı inceleme ekibine açık (uygulama içi satın
-- alma). Bu yüzden "Okulu sil" de açık; silinirse remove + seed ile geri kurun.
-- Deneme 2099'a kadar sürer, okul salt-okunur olmaz.

begin;

do $$
begin
  if exists (select 1 from public.schools where id = 'a5000000-0000-4000-8000-000000000001') then
    raise exception 'Demo okulu zaten var; önce demo_mobil_spor_okulu_remove.sql çalıştırın.';
  end if;
end $$;

select set_config('app.consent_channel', 'parent', true);

-- ---------------------------------------------------------------- hesaplar
create temp table demo_users (id uuid, email text, name text, role_id bigint, phone text) on commit drop;
insert into demo_users values
  ('a5000000-0000-4000-8000-0000000000a1', 'demo.yonetici@mobilsporokulu.com',  'Selim Aydemir', 9, '5310000001'),
  ('a5000000-0000-4000-8000-0000000000a2', 'demo.antrenor@mobilsporokulu.com',  'Okan Yurt',     4, '5310000002'),
  ('a5000000-0000-4000-8000-0000000000a3', 'demo.antrenor2@mobilsporokulu.com', 'Derya Uslu',    4, '5310000003'),
  ('a5000000-0000-4000-8000-0000000000a4', 'demo.veli@mobilsporokulu.com',      'Seda Karataş',  8, '5310000004');

insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
  confirmation_token, recovery_token, email_change_token_new, email_change,
  email_change_token_current, phone_change, phone_change_token,
  reauthentication_token, is_sso_user, is_anonymous
)
select '00000000-0000-0000-0000-000000000000', u.id, 'authenticated', 'authenticated',
       u.email, extensions.crypt('MobilDemo2026!', extensions.gen_salt('bf')), now(),
       '{"provider":"email","providers":["email"]}'::jsonb,
       jsonb_build_object('name', u.name, 'created_by_manager', true, 'email_verified', true, 'brand', 'public'),
       now(), now(), '', '', '', '', '', '', '', '', false, false
  from demo_users u;

insert into auth.identities (id, user_id, provider_id, identity_data, provider, created_at, updated_at)
select gen_random_uuid(), u.id, u.id::text,
       jsonb_build_object('sub', u.id::text, 'email', u.email,
                          'email_verified', true, 'phone_verified', false),
       'email', now(), now()
  from demo_users u;

-- Genel müdür önce okulsuz: okulun owner_id'si profile bağlı, kurucu
-- yetkilerini okulun insert tetikleyicisi verir.
insert into public.profiles (id, school_id, full_name, email, phone_number, status, role_id)
select id, null, name, email, phone, 'active', role_id from demo_users where role_id = 9;

insert into public.schools (
  id, name, subscription_status, owner_id, trial_starts_at, trial_ends_at,
  city, district, address, is_self_service, brand
) values (
  'a5000000-0000-4000-8000-000000000001', 'Örnek Spor Akademisi', 'trial',
  'a5000000-0000-4000-8000-0000000000a1', now(), timestamptz '2099-12-31 00:00+00',
  'Ankara', 'Çankaya', 'Kızılırmak Mah. Spor Cad. No: 12', true, 'public'
);

-- Abonelik: faturalı (self-service) okul, bitmeyen deneme. İnceleme ekibi
-- abonelik ekranını görür ve sandbox'ta satın alma dener; deneme hiç
-- bitmediği için okul salt-okunur olmaz. Satın alma yapılırsa okul o pakete
-- geçer; yeniden çalıştırma (remove + seed) denemeye döndürür.
insert into public.school_subscriptions (school_id, plan, status, trial_ends_at)
values ('a5000000-0000-4000-8000-000000000001', 'trial', 'trialing', timestamptz '2099-12-31 00:00+00')
on conflict (school_id) do update
  set plan = 'trial', status = 'trialing', trial_ends_at = excluded.trial_ends_at,
      current_period_ends_at = null, store = null, product_id = null, will_renew = false;

update public.profiles set school_id = 'a5000000-0000-4000-8000-000000000001'
 where id = 'a5000000-0000-4000-8000-0000000000a1';

insert into public.profiles (id, school_id, full_name, email, phone_number, status, role_id, birth_of_date)
select id, 'a5000000-0000-4000-8000-000000000001', name, email, phone, 'active', role_id,
       case role_id when 4 then date '1991-03-11' else date '1986-06-24' end
  from demo_users where role_id <> 9;

-- ------------------------------------------------- şube, branş, sınıf, program
insert into public.branches (id, school_id, name, address, email, phone_number, status) values
  ('a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-000000000001', 'Çankaya',
   'Kızılırmak Mah. Spor Cad. No: 12, Çankaya/Ankara', 'cankaya@ornekspor.example', '3126001020', 'active'),
  ('a5000000-0000-4000-8000-0000000000b2', 'a5000000-0000-4000-8000-000000000001', 'Yenimahalle',
   'Batıkent Mah. Atlet Sok. No: 5, Yenimahalle/Ankara', 'yenimahalle@ornekspor.example', '3126001030', 'active');

insert into public.sports (id, school_id, name) values
  ('a5000000-0000-4000-8000-0000000000c1', 'a5000000-0000-4000-8000-000000000001', 'Futbol'),
  ('a5000000-0000-4000-8000-0000000000c2', 'a5000000-0000-4000-8000-000000000001', 'Basketbol'),
  ('a5000000-0000-4000-8000-0000000000c3', 'a5000000-0000-4000-8000-000000000001', 'Voleybol');

insert into public.branch_sport_links (branch_id, sport_id, school_id)
select b, s, 'a5000000-0000-4000-8000-000000000001'
  from (values
    ('a5000000-0000-4000-8000-0000000000b1'::uuid, 'a5000000-0000-4000-8000-0000000000c1'::uuid),
    ('a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-0000000000c2'),
    ('a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-0000000000c3'),
    ('a5000000-0000-4000-8000-0000000000b2', 'a5000000-0000-4000-8000-0000000000c1'),
    ('a5000000-0000-4000-8000-0000000000b2', 'a5000000-0000-4000-8000-0000000000c2')
  ) x(b, s);

create temp table demo_classes (id uuid, branch_id uuid, sport_id uuid, name text, quota smallint, coach uuid, fee numeric) on commit drop;
insert into demo_classes values
  ('a5000000-0000-4000-8000-0000000000d1', 'a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-0000000000c1', 'U9 Futbol',     16, 'a5000000-0000-4000-8000-0000000000a2', 1750),
  ('a5000000-0000-4000-8000-0000000000d2', 'a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-0000000000c1', 'U11 Futbol',    18, 'a5000000-0000-4000-8000-0000000000a2', 1750),
  ('a5000000-0000-4000-8000-0000000000d3', 'a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-0000000000c2', 'U12 Basketbol', 14, 'a5000000-0000-4000-8000-0000000000a3', 1900),
  ('a5000000-0000-4000-8000-0000000000d4', 'a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-0000000000c3', 'U13 Voleybol',  14, 'a5000000-0000-4000-8000-0000000000a3', 1800),
  ('a5000000-0000-4000-8000-0000000000d5', 'a5000000-0000-4000-8000-0000000000b2', 'a5000000-0000-4000-8000-0000000000c1', 'U10 Futbol',    16, 'a5000000-0000-4000-8000-0000000000a2', 1750),
  ('a5000000-0000-4000-8000-0000000000d6', 'a5000000-0000-4000-8000-0000000000b2', 'a5000000-0000-4000-8000-0000000000c2', 'U10 Basketbol', 12, 'a5000000-0000-4000-8000-0000000000a3', 1900);

insert into public.classes (id, branch_id, sport_id, name, school_id, quota)
select id, branch_id, sport_id, name, 'a5000000-0000-4000-8000-000000000001', quota from demo_classes;

insert into public.branch_class_links (branch_id, class_id, school_id)
select branch_id, id, 'a5000000-0000-4000-8000-000000000001' from demo_classes;

-- weekday = ISO (1 = Pazartesi).
insert into public.class_schedule_slots (class_id, school_id, weekday, start_time)
select c, 'a5000000-0000-4000-8000-000000000001', w, t::time
  from (values
    ('a5000000-0000-4000-8000-0000000000d1'::uuid, 2, '17:00'), ('a5000000-0000-4000-8000-0000000000d1', 4, '17:00'),
    ('a5000000-0000-4000-8000-0000000000d2', 1, '17:30'), ('a5000000-0000-4000-8000-0000000000d2', 3, '17:30'),
    ('a5000000-0000-4000-8000-0000000000d2', 6, '10:00'),
    ('a5000000-0000-4000-8000-0000000000d3', 2, '18:30'), ('a5000000-0000-4000-8000-0000000000d3', 5, '18:30'),
    ('a5000000-0000-4000-8000-0000000000d4', 1, '18:30'), ('a5000000-0000-4000-8000-0000000000d4', 4, '18:30'),
    ('a5000000-0000-4000-8000-0000000000d5', 3, '16:30'), ('a5000000-0000-4000-8000-0000000000d5', 6, '12:00'),
    ('a5000000-0000-4000-8000-0000000000d6', 1, '16:00'), ('a5000000-0000-4000-8000-0000000000d6', 5, '16:00'),
    ('a5000000-0000-4000-8000-0000000000d6', 7, '11:00')
  ) x(c, w, t);

insert into public.coach_class_links (school_id, profile_id, class_id)
select 'a5000000-0000-4000-8000-000000000001', coach, id from demo_classes;

insert into public.profile_branch_links (profile_id, branch_id, school_id)
select p, b, 'a5000000-0000-4000-8000-000000000001'
  from (values
    ('a5000000-0000-4000-8000-0000000000a2'::uuid, 'a5000000-0000-4000-8000-0000000000b1'::uuid),
    ('a5000000-0000-4000-8000-0000000000a2', 'a5000000-0000-4000-8000-0000000000b2'),
    ('a5000000-0000-4000-8000-0000000000a3', 'a5000000-0000-4000-8000-0000000000b1'),
    ('a5000000-0000-4000-8000-0000000000a3', 'a5000000-0000-4000-8000-0000000000b2'),
    ('a5000000-0000-4000-8000-0000000000a4', 'a5000000-0000-4000-8000-0000000000b1')
  ) x(p, b);

-- Antrenörler veliye mesaj atabilsin (rolün isteğe bağlı yetkisi).
insert into public.profile_permissions (profile_id, school_id, permission, granted_by)
select p, 'a5000000-0000-4000-8000-000000000001', 'communication.message', 'a5000000-0000-4000-8000-0000000000a1'
  from (values ('a5000000-0000-4000-8000-0000000000a2'::uuid), ('a5000000-0000-4000-8000-0000000000a3')) x(p);

-- ---------------------------------------------------------------- sporcular
create temp table demo_athletes (
  id uuid default gen_random_uuid(), name text, gender public.gender_type, dob date,
  class_id uuid, blood public.blood_type, h numeric, w numeric, hp text, rep boolean,
  c_health boolean, c_photo boolean, c_promo boolean, reg date, contract_end date
) on commit drop;

-- Can'ın doğum günü bir hafta sonra (9 yaşına girer): velinin kutusundaki
-- "doğum günü yaklaşıyor" bildirimi ve personelin Hatırlatmalar sekmesi.
insert into demo_athletes (id, name, gender, dob, class_id, blood, h, w, hp, rep, c_health, c_photo, c_promo, reg, contract_end) values
  ('a5000000-0000-4000-8000-000000000101', 'Zeynep Karataş', 'female', '2013-05-14', 'a5000000-0000-4000-8000-0000000000d4', 'A+', 156, 44, 'Polen alerjisi; bahar aylarında antihistaminik kullanıyor.', true, true, true, true, current_date - 450, current_date + 210),
  ('a5000000-0000-4000-8000-000000000102', 'Can Karataş',    'male',   (current_date + 7 - interval '9 years')::date, 'a5000000-0000-4000-8000-0000000000d1', '0+', 128, 27, null, true, true, true, false, current_date - 300, current_date + 210);

insert into demo_athletes (name, gender, dob, class_id, blood, h, w, hp, rep, c_health, c_photo, c_promo, reg, contract_end) values
  ('Emir Yıldız',    'male',   '2017-02-11', 'a5000000-0000-4000-8000-0000000000d1', 'A+',  131, 29, null, true,  true,  true,  true,  current_date - 440, current_date + 210),
  ('Ali Kurt',       'male',   '2017-06-03', 'a5000000-0000-4000-8000-0000000000d1', 'B+',  126, 26, null, true,  true,  true,  false, current_date - 420, current_date + 210),
  ('Yusuf Aydın',    'male',   '2017-08-19', 'a5000000-0000-4000-8000-0000000000d1', null,  124, 25, null, null,  false, true,  false, current_date - 260, current_date + 7),
  ('Kerem Şahin',    'male',   '2017-01-27', 'a5000000-0000-4000-8000-0000000000d1', '0-',  133, 30, null, true,  true,  false, false, current_date - 440, current_date + 210),
  ('Ömer Çelik',     'male',   '2017-04-15', 'a5000000-0000-4000-8000-0000000000d1', 'A-',  129, 28, 'Astım (hafif); antrenmana inhaler ile gelir.', true, true, true, true, current_date - 30, current_date + 210),
  ('Mert Doğan',     'male',   '2015-03-12', 'a5000000-0000-4000-8000-0000000000d2', 'A+',  142, 35, null, true,  true,  true,  true,  current_date - 800, current_date + 210),
  ('Efe Koç',        'male',   '2015-07-25', 'a5000000-0000-4000-8000-0000000000d2', 'B+',  140, 33, null, true,  true,  true,  true,  current_date - 800, current_date + 210),
  ('Arda Özdemir',   'male',   '2015-11-02', 'a5000000-0000-4000-8000-0000000000d2', '0+',  138, 32, null, true,  true,  true,  false, current_date - 680, current_date + 210),
  ('Baran Güneş',    'male',   '2015-05-30', 'a5000000-0000-4000-8000-0000000000d2', 'AB+', 144, 37, null, true,  true,  true,  true,  current_date - 450, current_date + 210),
  ('Eymen Polat',    'male',   '2015-09-14', 'a5000000-0000-4000-8000-0000000000d2', null,  139, 34, null, null,  false, false, false, current_date - 230, current_date + 7),
  ('Deniz Acar',     'male',   '2015-01-08', 'a5000000-0000-4000-8000-0000000000d2', 'A-',  146, 38, 'Fıstık alerjisi.', true, true, true, true, current_date - 770, current_date + 210),
  ('Ege Tekin',      'male',   '2014-02-21', 'a5000000-0000-4000-8000-0000000000d3', '0+',  152, 41, null, true,  true,  true,  true,  current_date - 450, current_date + 210),
  ('Defne Şimşek',   'female', '2014-06-17', 'a5000000-0000-4000-8000-0000000000d3', 'A+',  149, 38, null, true,  true,  true,  false, current_date - 450, current_date + 210),
  ('Kaan Yalçın',    'male',   '2014-10-05', 'a5000000-0000-4000-8000-0000000000d3', 'B-',  150, 42, null, true,  true,  true,  true,  current_date - 390, current_date + 210),
  ('Ela Aksoy',      'female', '2014-12-29', 'a5000000-0000-4000-8000-0000000000d3', '0+',  147, 37, null, true,  true,  false, false, current_date - 320, current_date + 210),
  ('Poyraz Kılıç',   'male',   '2014-04-09', 'a5000000-0000-4000-8000-0000000000d3', 'A+',  155, 45, null, true,  true,  true,  true,  current_date - 800, current_date + 210),
  ('Ecrin Bulut',    'female', '2013-03-03', 'a5000000-0000-4000-8000-0000000000d4', 'B+',  158, 46, null, true,  true,  true,  true,  current_date - 800, current_date + 210),
  ('Nehir Karaca',   'female', '2013-08-22', 'a5000000-0000-4000-8000-0000000000d4', '0+',  154, 43, null, true,  true,  true,  false, current_date - 450, current_date + 210),
  ('Asya Uçar',      'female', '2013-01-16', 'a5000000-0000-4000-8000-0000000000d4', 'AB-', 160, 47, null, true,  true,  true,  true,  current_date - 800, current_date + 210),
  ('Lina Ateş',      'female', '2013-11-11', 'a5000000-0000-4000-8000-0000000000d4', null,  151, 41, null, null,  false, true,  false, current_date - 20, current_date + 210),
  ('Duru Erdem',     'female', '2013-06-28', 'a5000000-0000-4000-8000-0000000000d4', 'A-',  157, 45, null, true,  true,  true,  true,  current_date - 660, current_date + 210),
  ('Miraç Tunç',     'male',   '2016-05-07', 'a5000000-0000-4000-8000-0000000000d5', 'A+',  134, 30, null, true,  true,  true,  true,  current_date - 440, current_date + 210),
  ('Aras Bozkurt',   'male',   '2016-09-13', 'a5000000-0000-4000-8000-0000000000d5', '0+',  131, 28, null, true,  true,  true,  false, current_date - 440, current_date + 210),
  ('Ayaz Coşkun',    'male',   '2016-02-24', 'a5000000-0000-4000-8000-0000000000d5', 'B+',  136, 31, null, true,  true,  true,  true,  current_date - 290, current_date + 210),
  ('Rüzgar Kaplan',  'male',   '2016-12-01', 'a5000000-0000-4000-8000-0000000000d5', null,  129, 27, null, null,  false, false, false, current_date - 10, current_date + 210),
  ('Mira Sarı',      'female', '2016-03-19', 'a5000000-0000-4000-8000-0000000000d6', 'A+',  133, 29, null, true,  true,  true,  true,  current_date - 440, current_date + 210),
  ('Eylül Toprak',   'female', '2016-09-30', 'a5000000-0000-4000-8000-0000000000d6', '0-',  130, 27, null, true,  true,  true,  false, current_date - 440, current_date + 210),
  ('Batu Karaman',   'male',   '2016-07-11', 'a5000000-0000-4000-8000-0000000000d6', 'B+',  135, 31, null, true,  true,  true,  true,  current_date - 310, current_date + 210),
  ('Elif Su Özkan',  'female', '2016-01-23', 'a5000000-0000-4000-8000-0000000000d6', 'A-',  132, 28, null, true,  true,  true,  true,  current_date - 420, current_date + 210);

insert into public.athletes (
  id, branch_id, gender, blood_type, height, weight, date_of_birth,
  registration_date, contract_end_date, approval_status, school_id, class_id,
  full_name, health_problems, has_health_report,
  health_consent_at, photo_consent_at, promo_photo_consent_at, is_deleted
)
select a.id, c.branch_id, a.gender, a.blood, a.h, a.w, a.dob,
       a.reg, a.contract_end, 'active', 'a5000000-0000-4000-8000-000000000001', a.class_id,
       a.name, a.hp, a.rep,
       case when a.c_health then (a.reg + 1 + time '20:15') at time zone 'Europe/Istanbul' end,
       case when a.c_photo  then (a.reg + 1 + time '20:15') at time zone 'Europe/Istanbul' end,
       case when a.c_promo  then (a.reg + 1 + time '20:16') at time zone 'Europe/Istanbul' end,
       false
  from demo_athletes a join demo_classes c on c.id = a.class_id;

insert into public.parent_athlete_links (profile_id, athlete_id, school_id) values
  ('a5000000-0000-4000-8000-0000000000a4', 'a5000000-0000-4000-8000-000000000101', 'a5000000-0000-4000-8000-000000000001'),
  ('a5000000-0000-4000-8000-0000000000a4', 'a5000000-0000-4000-8000-000000000102', 'a5000000-0000-4000-8000-000000000001');

-- ------------------------------------------------------------------ yoklama
-- Son 6 hafta, bugün hariç: bugünün sınıfları "yoklama bekliyor" görünür ve
-- inceleme ekibi yoklama alabilir. Veli bağlantılarından sonra: dünkü
-- yoklamalar velinin kutusuna bildirim olarak düşer.
insert into public.attendances (
  school_id, branch_id, class_id, athlete_id, attendance_date, status,
  coach_id, created_by, created_at
)
select 'a5000000-0000-4000-8000-000000000001', c.branch_id, c.id, a.id, d::date,
       case
         when abs(hashtext(a.name || d::date::text)) % 100 < 85 then 'present'
         when abs(hashtext(a.name || d::date::text)) % 100 < 94 then 'absent'
         else 'excused'
       end::public.attendance_status,
       c.coach, c.coach,
       (d::date + s.start_time + interval '95 minutes') at time zone 'Europe/Istanbul'
  from demo_athletes a
  join demo_classes c on c.id = a.class_id
  join public.class_schedule_slots s on s.class_id = c.id
  cross join generate_series(current_date - 42, current_date - 1, interval '1 day') d
 where extract(isodow from d) = s.weekday
   and d::date >= a.reg;

-- ------------------------------------------------------------------- finans
insert into public.income_expense_items (id, school_id, name, value, type) values
  ('a5000000-0000-4000-8000-0000000000e1', 'a5000000-0000-4000-8000-000000000001', 'Aylık Aidat',          1750,  'income'),
  ('a5000000-0000-4000-8000-0000000000e2', 'a5000000-0000-4000-8000-000000000001', 'Forma Seti',           1250,  'income'),
  ('a5000000-0000-4000-8000-0000000000e3', 'a5000000-0000-4000-8000-000000000001', 'Salon Kirası',         30000, 'expense'),
  ('a5000000-0000-4000-8000-0000000000e4', 'a5000000-0000-4000-8000-000000000001', 'Antrenman Malzemesi',  8500,  'expense');

insert into public.branch_income_expense_item_links (branch_id, income_expense_item_id, school_id)
select b.id, i.id, 'a5000000-0000-4000-8000-000000000001'
  from public.branches b, public.income_expense_items i
 where b.school_id = 'a5000000-0000-4000-8000-000000000001'
   and i.school_id = 'a5000000-0000-4000-8000-000000000001';

insert into public.discounts (id, school_id, name, type, value) values
  ('a5000000-0000-4000-8000-0000000000f1', 'a5000000-0000-4000-8000-000000000001', 'Kardeş İndirimi', 'percentage', 10);

insert into public.branch_discount_links (branch_id, discount_id, school_id)
select id, 'a5000000-0000-4000-8000-0000000000f1', school_id
  from public.branches where school_id = 'a5000000-0000-4000-8000-000000000001';

-- Üç ay: m = 0 bu ay, 1 geçen ay, 2 iki ay önce. Vade ayın 10'u. İki ay
-- önce ödenmiş (birkaç kısmi), geçen ay çoğu ödenmiş (Can'ınki gecikmiş),
-- bu ay açık.
create temp table demo_dues on commit drop as
select gen_random_uuid() as id, a.id as athlete_id, a.name, cu.id as customer_id, c.branch_id,
       m.m,
       (array['Ocak','Şubat','Mart','Nisan','Mayıs','Haziran','Temmuz','Ağustos','Eylül','Ekim','Kasım','Aralık'])
         [extract(month from m.start)::int] || ' ' || extract(year from m.start)::int as label,
       (m.start + 9) as expected_date,
       c.fee as base,
       case when a.id = 'a5000000-0000-4000-8000-000000000102' then round(c.fee * 0.10) else 0 end as discount,
       c.fee - case when a.id = 'a5000000-0000-4000-8000-000000000102' then round(c.fee * 0.10) else 0 end as net,
       case
         when m.m = 2 and abs(hashtext(a.name || 'm2')) % 100 < 6 then 'partial'
         when m.m = 2 then 'paid'
         when m.m = 1 and a.id = 'a5000000-0000-4000-8000-000000000101' then 'paid'
         when m.m = 1 and a.id = 'a5000000-0000-4000-8000-000000000102' then 'unpaid'
         when m.m = 1 and abs(hashtext(a.name || 'm1')) % 100 < 70 then 'paid'
         else 'unpaid'
       end as status,
       (abs(hashtext(a.name || m.m::text)) % 3) as method_ix,
       (abs(hashtext(a.name || m.m::text)) % 6) as early_days
  from demo_athletes a
  join demo_classes c on c.id = a.class_id
  join public.customers cu on cu.athlete_id = a.id
  cross join lateral (
    select g as m, (date_trunc('month', current_date) - make_interval(months => g))::date as start
      from generate_series(0, 2) g
  ) m
 where m.start >= date_trunc('month', a.reg)::date;

insert into public.financial_records (
  id, customer_id, income_expense_item_id, branch_id, type, name,
  expected_date, reminder_date, base_amount, discount_amount, net_amount,
  status, created_by, created_at, school_id, is_deleted, discount_id
)
select id, customer_id, 'a5000000-0000-4000-8000-0000000000e1', branch_id, 'due',
       label || ' Aidatı', expected_date, expected_date - 3, base, discount, net,
       status::public.payment_status, 'a5000000-0000-4000-8000-0000000000a1',
       ((expected_date - 9) + time '10:00') at time zone 'Europe/Istanbul',
       'a5000000-0000-4000-8000-000000000001', false,
       case when discount > 0 then 'a5000000-0000-4000-8000-0000000000f1'::uuid end
  from demo_dues;

insert into public.transactions (record_id, amount, method, transaction_date, processed_by, created_at, school_id, branch_id, is_deleted)
select id,
       case when status = 'partial' then round(net / 2) else net end,
       (array['cash', 'credit_card', 'transfer'])[method_ix + 1]::public.payment_method,
       (expected_date - early_days + time '18:40') at time zone 'Europe/Istanbul',
       'a5000000-0000-4000-8000-0000000000a1',
       (expected_date - early_days + time '18:40') at time zone 'Europe/Istanbul',
       'a5000000-0000-4000-8000-000000000001', branch_id, false
  from demo_dues where status in ('paid', 'partial');

-- Forma satışı (sporcu carisine gelir kaydı) ve giderler (dış cariler).
create temp table demo_other (
  id uuid default gen_random_uuid(), customer_id uuid, item uuid, branch_id uuid,
  type public.accounting_type, name text, expected date, net numeric, paid numeric,
  method public.payment_method
) on commit drop;

insert into demo_other (customer_id, item, branch_id, type, name, expected, net, paid, method)
select cu.id, 'a5000000-0000-4000-8000-0000000000e2', c.branch_id, 'income', 'Forma Seti',
       current_date - 60, 1250, 1250, 'credit_card'
  from demo_athletes a
  join demo_classes c on c.id = a.class_id
  join public.customers cu on cu.athlete_id = a.id
 where a.reg < current_date - 60
   and abs(hashtext(a.name || 'forma')) % 100 < 45;

insert into public.customers (id, display_name, type, phone, email, school_id, address) values
  ('a5000000-0000-4000-8000-000000000201', 'Çankaya Spor Salonu İşletmesi', 'external', '3126002040', 'muhasebe@cankayasalon.example', 'a5000000-0000-4000-8000-000000000001', 'Çankaya/Ankara'),
  ('a5000000-0000-4000-8000-000000000202', 'Atlet Spor Malzemeleri',        'external', '3126003050', 'satis@atletspor.example',      'a5000000-0000-4000-8000-000000000001', 'Kızılay/Ankara');

insert into demo_other (customer_id, item, branch_id, type, name, expected, net, paid, method)
select 'a5000000-0000-4000-8000-000000000201'::uuid, 'a5000000-0000-4000-8000-0000000000e3'::uuid,
       'a5000000-0000-4000-8000-0000000000b1'::uuid, 'expense'::public.accounting_type,
       d.label || ' Salon Kirası', d.expected_date, 30000, case when d.m = 0 then 0 else 30000 end,
       case when d.m = 0 then null else 'transfer' end::public.payment_method
  from (select distinct m, label, expected_date - 5 as expected_date from demo_dues) d;

insert into demo_other (customer_id, item, branch_id, type, name, expected, net, paid, method) values
  ('a5000000-0000-4000-8000-000000000202', 'a5000000-0000-4000-8000-0000000000e4', 'a5000000-0000-4000-8000-0000000000b1', 'expense', 'Top, huni ve antrenman yeleği', current_date - 40, 8500, 5000, 'credit_card');

insert into public.financial_records (
  id, customer_id, income_expense_item_id, branch_id, type, name,
  expected_date, base_amount, discount_amount, net_amount, status,
  created_by, created_at, school_id, is_deleted
)
select id, customer_id, item, branch_id, type, name, expected, net, 0, net,
       (case when paid >= net then 'paid' when paid > 0 then 'partial' else 'unpaid' end)::public.payment_status,
       'a5000000-0000-4000-8000-0000000000a1',
       ((expected - 10) + time '11:00') at time zone 'Europe/Istanbul',
       'a5000000-0000-4000-8000-000000000001', false
  from demo_other;

insert into public.transactions (record_id, amount, method, transaction_date, processed_by, created_at, school_id, branch_id, is_deleted)
select id, paid, method, (expected + time '12:00') at time zone 'Europe/Istanbul',
       'a5000000-0000-4000-8000-0000000000a1', (expected + time '12:00') at time zone 'Europe/Istanbul',
       'a5000000-0000-4000-8000-000000000001', branch_id, false
  from demo_other where paid > 0;

-- --------------------------------------------------- duyurular ve mesajlar
create temp table demo_ann (id uuid, title text, body text, at timestamptz, read boolean) on commit drop;
insert into demo_ann values
  ('a5000000-0000-4000-8000-000000000301', 'Yeni Sezona Hoş Geldiniz',
   'Değerli velilerimiz, sezon antrenmanlarımız başladı. Antrenman saatlerini ve yoklama sonuçlarını uygulamadan takip edebilirsiniz. Sorularınız için şube sorumlularımıza ulaşabilirsiniz. Başarılı bir sezon dileriz!',
   (current_date - 40 + time '10:00') at time zone 'Europe/Istanbul', true),
  ('a5000000-0000-4000-8000-000000000302', 'Hafta Sonu Antrenman Saatleri',
   'Bu hafta sonu salon bakımı nedeniyle Cumartesi antrenmanları bir saat geç başlayacaktır. Pazar antrenmanları olağan saatlerinde yapılacaktır.',
   (current_date - 6 + time '17:30') at time zone 'Europe/Istanbul', false),
  ('a5000000-0000-4000-8000-000000000303', 'Veli Toplantısı',
   'Aylık veli toplantımız önümüzdeki Pazar saat 11:00''de Çankaya şubemizde yapılacaktır. Sezon planı, turnuva takvimi ve forma siparişleri konuşulacaktır. Katılımınızı rica ederiz.',
   (current_date - 2 + time '12:00') at time zone 'Europe/Istanbul', false);

insert into public.notification_announcements (id, school_id, sender_id, title, body, role_ids, branch_ids, recipient_count, created_at)
select id, 'a5000000-0000-4000-8000-000000000001', 'a5000000-0000-4000-8000-0000000000a1',
       title, body, array[2, 3, 4, 5, 8, 9]::bigint[], '{}'::uuid[], 3, at
  from demo_ann;

insert into public.notifications (
  school_id, recipient_id, type, params, announcement_id, dedupe_key,
  read_at, push_status, pushed_at, created_at
)
select 'a5000000-0000-4000-8000-000000000001', u.id, 'announcement',
       jsonb_build_object('title', n.title, 'body', n.body, 'sender_name', 'Selim Aydemir', 'announcement_id', n.id),
       n.id, 'announcement:' || n.id,
       case when n.read then n.at + interval '2 hours' end, 'sent', n.at, n.at
  from demo_ann n
 cross join demo_users u
 where u.role_id <> 9;

insert into public.direct_messages (id, school_id, branch_id, athlete_id, sender_id, body, recipient_count, created_at) values
  ('a5000000-0000-4000-8000-000000000401', 'a5000000-0000-4000-8000-000000000001',
   'a5000000-0000-4000-8000-0000000000b1', 'a5000000-0000-4000-8000-000000000101',
   'a5000000-0000-4000-8000-0000000000a3',
   'Merhaba Seda Hanım, Zeynep son haftalarda servis ve manşette çok gelişti. Cumartesi günkü hazırlık maçında ilk altıda başlayacak. Dizliklerini ve su matarasını unutmamasını rica ederim. Derya Uslu',
   1, (current_date - 3 + time '19:05') at time zone 'Europe/Istanbul');

insert into public.notifications (
  school_id, recipient_id, type, params, direct_message_id, dedupe_key,
  push_status, pushed_at, created_at
)
select school_id, 'a5000000-0000-4000-8000-0000000000a4', 'direct_message',
       jsonb_build_object('direct_message_id', id, 'athlete_id', athlete_id,
                          'athlete_name', 'Zeynep Karataş', 'sender_name', 'Derya Uslu', 'body', body),
       id, 'direct_message:' || id, 'sent', created_at, created_at
  from public.direct_messages where id = 'a5000000-0000-4000-8000-000000000401';

-- Can'ın geçen ayki aidatı gecikmiş; doğum günü bir hafta sonra. Sabah
-- 09:00 işlerinin yazacağı satırların aynısı.
insert into public.notifications (school_id, recipient_id, type, params, dedupe_key, push_status, pushed_at, created_at)
select 'a5000000-0000-4000-8000-000000000001', 'a5000000-0000-4000-8000-0000000000a4', 'payment_overdue',
       jsonb_build_object('record_id', d.id, 'record_name', d.label || ' Aidatı',
                          'athlete_id', d.athlete_id, 'athlete_name', 'Can Karataş',
                          'amount', d.net, 'expected_date', d.expected_date, 'days', 3,
                          'sender_name', 'Örnek Spor Akademisi'),
       'payment_overdue:' || d.id || ':' || d.expected_date, 'sent',
       (current_date + time '09:00') at time zone 'Europe/Istanbul',
       (current_date + time '09:00') at time zone 'Europe/Istanbul'
  from demo_dues d
 where d.athlete_id = 'a5000000-0000-4000-8000-000000000102' and d.m = 1;

insert into public.notifications (school_id, recipient_id, type, params, dedupe_key, push_status, pushed_at, created_at) values
  ('a5000000-0000-4000-8000-000000000001', 'a5000000-0000-4000-8000-0000000000a4', 'child_birthday_upcoming',
   jsonb_build_object('athlete_id', 'a5000000-0000-4000-8000-000000000102', 'athlete_name', 'Can Karataş',
                      'date', (current_date + 7)::text, 'days', 7, 'age', 9, 'sender_name', 'Örnek Spor Akademisi'),
   'child_birthday_upcoming:a5000000-0000-4000-8000-000000000102:' || (current_date + 7)::text, 'sent',
   (current_date + time '09:00') at time zone 'Europe/Istanbul',
   (current_date + time '09:00') at time zone 'Europe/Istanbul');

-- --------------------------------------------------------------- ön kayıtlar
-- Görüşme tarihleri ileride: 14 günlük saklama süresi o tarihten işler.
insert into public.pre_registrations (
  school_id, full_name, gender, date_of_birth, phone, class_id, branch_id,
  has_health_report, has_sports_history, interviewer_name, interview_type,
  referral_source, interview_date, contract_possibility,
  parent_full_name, parent_phone, parent_email, height, weight, status,
  kvkk_approved_at, health_consent_at, photo_consent_at, promo_photo_consent_at, created_at
) values
  ('a5000000-0000-4000-8000-000000000001', 'Aylin Koçak', 'female', '2014-07-09', null,
   'a5000000-0000-4000-8000-0000000000d3', 'a5000000-0000-4000-8000-0000000000b1',
   true, true, 'Selim Aydemir', 'face_to_face', 'recommendation', current_date + 3, 'high',
   'Selin Koçak', '5311234501', 'selin.kocak@example.com', '148', '37', 'not_converted',
   now() - interval '3 days', now() - interval '3 days', now() - interval '3 days', now() - interval '3 days', now() - interval '3 days'),
  ('a5000000-0000-4000-8000-000000000001', 'Emre Şen', 'male', '2016-03-22', null,
   'a5000000-0000-4000-8000-0000000000d5', 'a5000000-0000-4000-8000-0000000000b2',
   null, false, 'Okan Yurt', 'phone', 'social_media', current_date + 2, 'moderate',
   'Hakan Şen', '5311234502', 'hakan.sen@example.com', '133', '29', 'not_converted',
   now() - interval '2 days', null, now() - interval '2 days', null, now() - interval '2 days'),
  ('a5000000-0000-4000-8000-000000000001', 'İpek Yavuz', 'female', '2013-11-30', null,
   'a5000000-0000-4000-8000-0000000000d4', 'a5000000-0000-4000-8000-0000000000b1',
   true, true, 'Derya Uslu', 'online', 'search_engine', current_date + 4, 'high',
   'Gülay Yavuz', '5311234503', 'gulay.yavuz@example.com', '152', '42', 'not_converted',
   now() - interval '1 day', now() - interval '1 day', now() - interval '1 day', now() - interval '1 day', now() - interval '1 day'),
  ('a5000000-0000-4000-8000-000000000001', 'Berk Ünal', 'male', '2015-09-05', null,
   'a5000000-0000-4000-8000-0000000000d2', 'a5000000-0000-4000-8000-0000000000b1',
   null, false, 'Selim Aydemir', 'face_to_face', 'passing_by', current_date + 7, 'low',
   'Murat Ünal', '5311234504', 'murat.unal@example.com', '139', '33', 'not_converted',
   null, null, null, null, now() - interval '5 hours');

-- ------------------------------------------------------------------ kontrol
select
  (select count(*) from public.athletes where school_id = 'a5000000-0000-4000-8000-000000000001') as sporcu,
  (select count(*) from public.attendances where school_id = 'a5000000-0000-4000-8000-000000000001') as yoklama,
  (select count(*) from public.financial_records where school_id = 'a5000000-0000-4000-8000-000000000001') as finans_kaydi,
  (select count(*) from public.transactions where school_id = 'a5000000-0000-4000-8000-000000000001') as tahsilat,
  (select count(*) from public.notifications where school_id = 'a5000000-0000-4000-8000-000000000001') as bildirim,
  (select count(*) from public.pre_registrations where school_id = 'a5000000-0000-4000-8000-000000000001') as on_kayit,
  (select string_agg(email || '→' || coalesce(raw_user_meta_data->>'brand', '?'), ', ')
     from auth.users where id in (select id from demo_users)) as hesaplar;

commit;
