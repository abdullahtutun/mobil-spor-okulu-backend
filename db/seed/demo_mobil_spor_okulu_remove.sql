-- demo_mobil_spor_okulu.sql'in kurduğu demo okulu ve dört hesabı siler. Yalnızca
-- sabit kimlikli demo okula (a5000000-…-000000000001) dokunur.

begin;

create temp table demo_school (id uuid) on commit drop;
insert into demo_school values ('a5000000-0000-4000-8000-000000000001');

create temp table demo_profiles on commit drop as
select id from public.profiles where school_id in (select id from demo_school)
union
select id from auth.users where email in (
  'demo.yonetici@mobilsporokulu.com', 'demo.antrenor@mobilsporokulu.com',
  'demo.antrenor2@mobilsporokulu.com', 'demo.veli@mobilsporokulu.com');

delete from public.notifications              where school_id in (select id from demo_school) or recipient_id in (select id from demo_profiles);
delete from public.direct_messages            where school_id in (select id from demo_school);
delete from public.notification_announcements where school_id in (select id from demo_school);
delete from public.transactions               where school_id in (select id from demo_school);
delete from public.financial_records          where school_id in (select id from demo_school);
delete from public.customers                  where school_id in (select id from demo_school);
delete from public.attendances                where school_id in (select id from demo_school);
delete from public.parent_athlete_links       where school_id in (select id from demo_school);
delete from public.athlete_consent_events     where school_id in (select id from demo_school);
delete from public.athletes                   where school_id in (select id from demo_school);
delete from public.pre_registrations          where school_id in (select id from demo_school);
delete from public.pre_registration_links     where school_id in (select id from demo_school);
delete from public.coach_class_links          where school_id in (select id from demo_school);
delete from public.class_schedule_slots       where school_id in (select id from demo_school);
delete from public.branch_class_links         where school_id in (select id from demo_school);
delete from public.branch_sport_links         where school_id in (select id from demo_school);
delete from public.branch_income_expense_item_links where school_id in (select id from demo_school);
delete from public.branch_discount_links      where school_id in (select id from demo_school);
delete from public.discounts                  where school_id in (select id from demo_school);
delete from public.income_expense_items       where school_id in (select id from demo_school);
delete from public.classes                    where school_id in (select id from demo_school);
delete from public.sports                     where school_id in (select id from demo_school);
delete from public.profile_permissions        where school_id in (select id from demo_school) or profile_id in (select id from demo_profiles);
delete from public.profile_branch_links       where school_id in (select id from demo_school);
delete from public.branches                   where school_id in (select id from demo_school);
delete from public.push_tokens                where profile_id in (select id from demo_profiles);
delete from public.notification_preferences   where profile_id in (select id from demo_profiles);
update public.schools set owner_id = null     where id in (select id from demo_school);
delete from public.profiles                   where id in (select id from demo_profiles);
delete from public.schools                    where id in (select id from demo_school);
delete from auth.users                        where id in (select id from demo_profiles);

commit;
