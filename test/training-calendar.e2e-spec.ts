import type { INestApplication } from '@nestjs/common';
import { Client } from 'pg';
import request from 'supertest';
import type { App } from 'supertest/types';
import {
  ATHLETES,
  BRANCH_A1,
  BRANCH_A2,
  SCHOOL_A,
  USERS,
} from './fixtures/seed-ids';
import { createTestApp } from './support/app';
import { startTestDatabase, type TestDatabase } from './support/database';
import { supabaseUserToken } from './support/tokens';

interface Lesson {
  date: string;
  class_id: string;
  class_name: string;
  branch_name: string;
  start_time: string;
  is_taken: boolean;
}
interface CalendarEvent {
  id: string;
  kind: string;
  title: string | null;
  class_id: string | null;
  branch_id: string | null;
  can_edit: boolean;
}
interface Holiday {
  date: string;
  code: string;
  name: string;
  starts_at: string | null;
}
interface Envelope<T> {
  success: boolean;
  code: string;
  data: T;
}
interface Calendar {
  holidays: Holiday[];
  lessons: Lesson[];
  events: CalendarEvent[];
  classes: { id: string; coaches: { id: string; name: string }[] }[];
  birthdays: { date: string; name: string; age: number }[];
  payments: {
    date: string;
    branch_id: string;
    count: number;
    amount: number;
  }[];
  can_manage: boolean;
  can_manage_school: boolean;
}
interface ParentCalendar {
  holidays: Holiday[];
  lessons: {
    date: string;
    is_held: boolean;
    off_reason: { code: string; name: string | null } | null;
  }[];
}

const CLASS_A1 = 'a0000000-0000-4000-8000-0000000000d1';
const CLASS_A2 = 'a0000000-0000-4000-8000-0000000000d2';
const CLASS_B = 'b0000000-0000-4000-8000-0000000000d1';

/**
 * 0013: takvim ve resmî tatiller. Seed'deki her sınıf haftada bir gün,
 * 17:00'de ders yapar; testler programı haftanın her gününe genişletir.
 */
describe('Antrenman takvimi (0013, gerçek Postgres)', () => {
  let db: TestDatabase;
  let app: INestApplication<App>;
  let pg: Client;

  const rpc = async <T>(name: string, body: object, userId?: string) => {
    const req = request(app.getHttpServer()).post(`/rpc/${name}`);
    if (userId) req.set('Authorization', `Bearer ${supabaseUserToken(userId)}`);
    const res = await req.send(body);
    return { status: res.status, body: res.body as Envelope<T> };
  };
  const calendar = async (from: string, to: string, userId: string) =>
    (
      await rpc<Calendar>(
        'get_training_calendar',
        { p_from: from, p_to: to },
        userId,
      )
    ).body;
  const datesOf = (c: Calendar) => [...new Set(c.lessons.map((l) => l.date))];

  beforeAll(async () => {
    db = await startTestDatabase({ seed: true });
    app = await createTestApp(db);
    pg = new Client({ connectionString: db.url });
    await pg.connect();
    await pg.query(`
      insert into public.class_schedule_slots (class_id, school_id, weekday, start_time)
      select c.id, c.school_id, d, time '17:00'
        from public.classes c cross join generate_series(1, 7) d
      on conflict (class_id, weekday) do nothing`);
  });

  afterAll(async () => {
    await pg?.end();
    await app?.close();
    await db?.stop();
  });

  it('tatil günü ders yok, diğer günlerde var; tatil listede', async () => {
    const env = await calendar(
      '2027-04-22',
      '2027-04-24',
      USERS.a.generalManager,
    );
    expect(env.success).toBe(true);
    expect(datesOf(env.data)).toEqual(['2027-04-22', '2027-04-24']);
    expect(env.data.holidays).toEqual([
      {
        date: '2027-04-23',
        code: 'national_sovereignty',
        name: 'Ulusal Egemenlik ve Çocuk Bayramı',
        starts_at: null,
      },
    ]);
  });

  it('2027 dini bayramları Diyanet takvimiyle aynı, arifeler 13:00', async () => {
    const { rows } = await pg.query<{ code: string; days: string }>(`
      select code, string_agg(to_char(day, 'MM-DD'), ',' order by day) as days
        from public.public_holidays
       where day between '2027-01-01' and '2027-12-31' and code like '%feast%'
       group by code order by code`);
    expect(rows).toEqual([
      { code: 'ramadan_feast', days: '03-09,03-10,03-11' },
      { code: 'ramadan_feast_eve', days: '03-08' },
      { code: 'sacrifice_feast', days: '05-16,05-17,05-18,05-19' },
      { code: 'sacrifice_feast_eve', days: '05-15' },
    ]);
    const { rows: eves } = await pg.query<{ s: string }>(
      "select distinct starts_at::text as s from public.public_holidays where code like '%_eve'",
    );
    expect(eves).toEqual([{ s: '13:00:00' }]);
  });

  it('aynı güne düşen iki tatil de döner (19 Mayıs 2027)', async () => {
    const env = await calendar('2027-05-19', '2027-05-19', USERS.a.coach);
    expect(env.data.holidays.map((h) => h.code)).toEqual([
      'sacrifice_feast',
      'youth_and_sports',
    ]);
    expect(env.data.lessons).toEqual([]);
  });

  it('yarım günde 13:00 öncesi ders yapılır, sonrası yapılmaz', async () => {
    const full = await calendar('2027-10-28', '2027-10-28', USERS.a.coach);
    expect(full.data.lessons).toEqual([]);

    // 28 Ekim 2027 perşembe.
    const classId = (await calendar('2027-10-27', '2027-10-27', USERS.a.coach))
      .data.lessons[0].class_id;
    const setTime = (t: string) =>
      pg.query(
        'update public.class_schedule_slots set start_time = $1 where class_id = $2 and weekday = 4',
        [t, classId],
      );
    await setTime('12:59');
    const morning = await calendar('2027-10-28', '2027-10-28', USERS.a.coach);
    expect(morning.data.lessons.map((l) => [l.class_id, l.start_time])).toEqual(
      [[classId, '12:59']],
    );
    await setTime('13:00');
    const noon = await calendar('2027-10-28', '2027-10-28', USERS.a.coach);
    expect(noon.data.lessons).toEqual([]);
    await setTime('17:00');
  });

  it('şube kapsamı: eğitmen yalnızca kendi şubesini, müdür okulu görür', async () => {
    const day = '2027-04-22';
    const manager = await calendar(day, day, USERS.a.generalManager);
    const coach = await calendar(day, day, USERS.a.coach);
    expect(coach.data.lessons.length).toBeGreaterThan(0);
    expect(manager.data.lessons.length).toBeGreaterThan(
      coach.data.lessons.length,
    );
    expect(new Set(coach.data.lessons.map((l) => l.branch_name)).size).toBe(1);

    const { rows } = await pg.query<{ id: string }>(
      'select id from public.classes where school_id = $1',
      [SCHOOL_A],
    );
    const own = rows.map((r) => r.id);
    for (const l of manager.data.lessons) expect(own).toContain(l.class_id);
  });

  it('veli, muhasebeci ve oturumsuz istek reddedilir', async () => {
    const day = { p_from: '2027-04-22', p_to: '2027-04-22' };
    for (const id of [USERS.a.parent, USERS.a.accountant]) {
      const { body } = await rpc('get_training_calendar', day, id);
      expect(body).toMatchObject({ success: false, code: 'forbidden' });
    }
    expect((await rpc('get_training_calendar', day)).status).not.toBe(200);
  });

  it('ters ya da çok geniş aralık validation', async () => {
    for (const [from, to] of [
      ['2027-04-23', '2027-04-22'],
      ['2027-01-01', '2027-12-31'],
    ]) {
      const env = await calendar(from, to, USERS.a.coach);
      expect(env).toMatchObject({ success: false, code: 'validation' });
    }
  });

  it('yoklama ekranı da tatilde ders göstermez ama programın saatini korur', async () => {
    const { body } = await rpc<{ is_scheduled: boolean; start_time: string }[]>(
      'get_daily_attendance',
      { p_school_id: SCHOOL_A, p_attendance_date: '2027-04-23' },
      USERS.a.coach,
    );
    expect(body.data.length).toBeGreaterThan(0);
    for (const c of body.data) {
      expect(c.is_scheduled).toBe(false);
      // Uygulamanın çevrimdışı şablonu buna güvenir.
      expect(c.start_time).toBe('17:00');
    }
  });

  it('bugün tatilse yoklama hatırlatması üretilmez', async () => {
    const run = async (holiday: boolean) => {
      await pg.query('begin');
      try {
        await pg.query('delete from public.attendances');
        await pg.query('delete from public.notifications');
        await pg.query(
          "update public.class_schedule_slots set start_time = '00:00'",
        );
        // Saat 00:30'dan önce koşan test de aynı sonucu versin.
        await pg.query(`create or replace function public.app_local_now()
          returns timestamp language sql stable as
          $$ select timestamp '2027-04-22 18:00' $$`);
        await pg.query(
          "delete from public.public_holidays where day = '2027-04-22'",
        );
        if (holiday) {
          await pg.query(
            "insert into public.public_holidays (day, code, name) values ('2027-04-22', 'x', 'x')",
          );
        }
        const { rows } = await pg.query<{ n: number }>(
          'select public.enqueue_attendance_reminders() as n',
        );
        return rows[0].n;
      } finally {
        await pg.query('rollback');
      }
    };
    expect(await run(false)).toBeGreaterThan(0);
    expect(await run(true)).toBe(0);
  });

  describe('okulun takvim kayıtları', () => {
    afterEach(() => pg.query('delete from public.school_calendar_events'));

    const save = async (
      userId: string,
      kind: string,
      from: string,
      to: string,
      extra: object = {},
    ) =>
      (
        await rpc<{ id: string }>(
          'save_calendar_event',
          { p_kind: kind, p_start_date: from, p_end_date: to, ...extra },
          userId,
        )
      ).body;
    const classesOn = async (
      day: string,
      userId: string = USERS.a.generalManager,
    ) =>
      (await calendar(day, day, userId)).data.lessons
        .map((l) => l.class_id)
        .sort();

    it('okulun tatili aralıktaki bütün dersleri kaldırır, silinince geri gelir', async () => {
      const saved = await save(
        USERS.a.generalManager,
        'closure',
        '2027-01-18',
        '2027-01-29',
        { p_title: '  Yarıyıl tatili ' },
      );
      expect(saved).toMatchObject({ success: true, code: 'ok' });
      const env = await calendar(
        '2027-01-17',
        '2027-01-30',
        USERS.a.generalManager,
      );
      expect(datesOf(env.data)).toEqual(['2027-01-17', '2027-01-30']);
      expect(env.data.events).toEqual([
        expect.objectContaining({
          id: saved.data.id,
          kind: 'closure',
          title: 'Yarıyıl tatili',
          can_edit: true,
        }),
      ]);

      // Diğer okul etkilenmez.
      expect(await classesOn('2027-01-20', USERS.b.generalManager)).toEqual([
        CLASS_B,
      ]);

      const deleted = await rpc(
        'delete_calendar_event',
        { p_id: saved.data.id },
        USERS.a.generalManager,
      );
      expect(deleted.body.success).toBe(true);
      expect(await classesOn('2027-01-20')).toEqual([CLASS_A1, CLASS_A2]);
    });

    it('tek dersin ve tek şubenin iptali yalnızca onları kaldırır', async () => {
      await save(USERS.a.branchManager, 'closure', '2027-02-03', '2027-02-03', {
        p_class_id: CLASS_A1,
      });
      expect(await classesOn('2027-02-03')).toEqual([CLASS_A2]);
      expect(await classesOn('2027-02-04')).toEqual([CLASS_A1, CLASS_A2]);
      await save(
        USERS.a.generalManager,
        'closure',
        '2027-02-04',
        '2027-02-04',
        { p_branch_id: BRANCH_A2 },
      );
      expect(await classesOn('2027-02-04')).toEqual([CLASS_A1]);
    });

    it('tatilde açık okulda ders var; iptal yine kazanır', async () => {
      await save(USERS.a.generalManager, 'open', '2027-04-23', '2027-04-23');
      expect(await classesOn('2027-04-23')).toEqual([CLASS_A1, CLASS_A2]);
      await save(
        USERS.a.generalManager,
        'closure',
        '2027-04-23',
        '2027-04-23',
        { p_class_id: CLASS_A2 },
      );
      expect(await classesOn('2027-04-23')).toEqual([CLASS_A1]);
      // Yoklama ekranı aynı cevabı verir.
      const { body } = await rpc<{ class_id: string; is_scheduled: boolean }[]>(
        'get_daily_attendance',
        { p_school_id: SCHOOL_A, p_attendance_date: '2027-04-23' },
        USERS.a.generalManager,
      );
      expect(
        body.data.filter((c) => c.is_scheduled).map((c) => c.class_id),
      ).toEqual([CLASS_A1]);
    });

    it('şube müdürü bütün okul, başka şube ve başka okul için kayıt açamaz', async () => {
      const day = '2027-02-03';
      const bm = USERS.a.branchManager;
      expect((await save(bm, 'closure', day, day)).code).toBe('forbidden');
      expect(
        (await save(bm, 'closure', day, day, { p_branch_id: BRANCH_A2 })).code,
      ).toBe('not_found');
      for (const id of [CLASS_A2, CLASS_B]) {
        expect(
          (await save(bm, 'closure', day, day, { p_class_id: id })).code,
        ).toBe('not_found');
      }
      expect(
        (await save(bm, 'closure', day, day, { p_branch_id: BRANCH_A1 }))
          .success,
      ).toBe(true);
    });

    it('şube müdürü okulun kaydını görür ama değiştiremez, silemez', async () => {
      const day = '2027-02-03';
      const { data } = await save(USERS.a.generalManager, 'closure', day, day);
      const seen = await calendar(day, day, USERS.a.branchManager);
      expect(seen.data).toMatchObject({
        can_manage: true,
        can_manage_school: false,
      });
      expect(seen.data.events[0]).toMatchObject({
        id: data.id,
        can_edit: false,
      });
      const bm = USERS.a.branchManager;
      expect(
        (
          await save(bm, 'closure', day, day, {
            p_id: data.id,
            p_branch_id: BRANCH_A1,
          })
        ).code,
      ).toBe('not_found');
      expect(
        (await rpc('delete_calendar_event', { p_id: data.id }, bm)).body.code,
      ).toBe('not_found');
      expect(
        (
          await rpc(
            'delete_calendar_event',
            { p_id: data.id },
            USERS.b.generalManager,
          )
        ).body.code,
      ).toBe('not_found');
    });

    it('başka şubenin kaydı görünmez; eğitmen ve veli yazamaz', async () => {
      const day = '2027-02-03';
      await save(USERS.a.generalManager, 'closure', day, day, {
        p_class_id: CLASS_A2,
      });
      const coach = await calendar(day, day, USERS.a.coach);
      expect(coach.data.events).toEqual([]);
      expect(coach.data.can_manage).toBe(false);
      for (const id of [USERS.a.coach, USERS.a.parent, USERS.a.accountant]) {
        expect(
          (await save(id, 'closure', day, day, { p_class_id: CLASS_A1 })).code,
        ).toBe('forbidden');
      }
    });

    it('geçersiz istekler ve yinelenen kayıt', async () => {
      const gm = USERS.a.generalManager;
      const day = '2027-02-03';
      expect((await save(gm, 'closure', day, '2027-02-02')).code).toBe(
        'validation',
      );
      expect((await save(gm, 'x', day, day)).code).toBe('validation');
      expect((await save(gm, 'closure', day, '2029-02-03')).code).toBe(
        'validation',
      );
      expect(
        (await save(gm, 'closure', day, day, { p_title: 'a'.repeat(81) })).code,
      ).toBe('validation');
      expect(
        (
          await save(gm, 'closure', day, day, {
            p_branch_id: BRANCH_A1,
            p_class_id: CLASS_A1,
          })
        ).code,
      ).toBe('validation');
      const first = await save(gm, 'closure', day, day);
      expect((await save(gm, 'closure', day, day)).code).toBe('conflict');
      // Kendisini değiştirmek yineleme sayılmaz.
      const edited = await save(gm, 'closure', day, day, {
        p_id: first.data.id,
        p_title: 'Turnuva',
      });
      expect(edited.success).toBe(true);
    });
  });

  it('dersin yoklaması alındıysa is_taken; sınıfların eğitmenleri gelir', async () => {
    const env = await calendar(
      '2026-09-07',
      '2026-09-08',
      USERS.a.generalManager,
    );
    const taken = env.data.lessons.filter((l) => l.is_taken).map((l) => l.date);
    expect([...new Set(taken)]).toEqual(['2026-09-07']);
    expect(env.data.classes.find((c) => c.id === CLASS_A1)?.coaches).toEqual([
      { id: USERS.a.coach, name: 'Okan Deneme' },
    ]);
  });

  it('doğum günleri şube kapsamında ve birthday_falls_on ile aynı', async () => {
    const april = await calendar(
      '2027-03-29',
      '2027-05-02',
      USERS.a.generalManager,
    );
    expect(april.data.birthdays).toEqual([
      expect.objectContaining({
        date: '2027-04-10',
        name: 'Deniz Deneme',
        age: 11,
      }),
    ]);
    const feb = await calendar('2027-02-01', '2027-02-28', USERS.a.coach);
    expect(feb.data.birthdays).toEqual([]);

    await pg.query(
      "update public.athletes set date_of_birth = '2016-02-29' where id = $1",
      [ATHLETES.deniz],
    );
    try {
      for (const [from, to, day] of [
        ['2027-02-22', '2027-03-07', '2027-02-28'],
        ['2028-02-22', '2028-03-07', '2028-02-29'],
      ]) {
        const env = await calendar(from, to, USERS.a.coach);
        expect(env.data.birthdays.map((b) => b.date)).toEqual([day]);
        const { rows } = await pg.query<{ d: string }>(
          `select to_char(d, 'YYYY-MM-DD') as d
             from generate_series($1::timestamp, $2::timestamp, interval '1 day') d
            where public.birthday_falls_on('2016-02-29', d::date)`,
          [from, to],
        );
        expect(rows.map((r) => r.d)).toEqual([day]);
      }
    } finally {
      await pg.query(
        "update public.athletes set date_of_birth = '2016-04-10' where id = $1",
        [ATHLETES.deniz],
      );
    }
  });

  it('vadeler yalnızca finance.view yetkisine, kalan tutarla', async () => {
    // Ege ödemedi (1500), Ada yarısını ödedi (750); Deniz ödedi.
    const range = ['2026-09-07', '2026-09-13'] as const;
    const bm = await calendar(...range, USERS.a.branchManager);
    expect(bm.data.payments).toEqual([
      { date: '2026-09-10', branch_id: BRANCH_A1, count: 1, amount: 1500 },
    ]);
    const gm = await calendar(...range, USERS.a.generalManager);
    expect(gm.data.payments.reduce((sum, p) => sum + Number(p.amount), 0)).toBe(
      2250,
    );
    const coach = await calendar(...range, USERS.a.coach);
    expect(coach.data.payments).toEqual([]);
  });

  describe('veli', () => {
    const parentCalendar = async (athleteId: string, userId: string) =>
      (
        await rpc<ParentCalendar>(
          'parent_get_calendar',
          {
            p_athlete_id: athleteId,
            p_from: '2027-04-22',
            p_to: '2027-04-24',
          },
          userId,
        )
      ).body;

    it('çocuğunun derslerini, yapılmayanları nedeniyle görür', async () => {
      await pg.query(
        `insert into public.school_calendar_events (school_id, kind, start_date, end_date, title)
         values ($1, 'closure', '2027-04-24', '2027-04-24', 'Turnuva')`,
        [SCHOOL_A],
      );
      try {
        const env = await parentCalendar(ATHLETES.deniz, USERS.a.parent);
        expect(
          env.data.lessons.map((l) => [l.date, l.is_held, l.off_reason]),
        ).toEqual([
          ['2027-04-22', true, null],
          [
            '2027-04-23',
            false,
            {
              code: 'national_sovereignty',
              name: 'Ulusal Egemenlik ve Çocuk Bayramı',
            },
          ],
          ['2027-04-24', false, { code: 'closure', name: 'Turnuva' }],
        ]);
        expect(env.data.holidays).toHaveLength(1);
      } finally {
        await pg.query('delete from public.school_calendar_events');
      }
    });

    it('başkasının çocuğu bulunamaz; personel ve pasif veli giremez', async () => {
      expect((await parentCalendar(ATHLETES.ada, USERS.a.parent)).code).toBe(
        'not_found',
      );
      expect((await parentCalendar(ATHLETES.deniz, USERS.a.coach)).code).toBe(
        'forbidden',
      );
      expect(
        (await parentCalendar(ATHLETES.ege, USERS.a.passiveParent)).code,
      ).toBe('forbidden');
    });
  });

  describe('"yarın ders yok" bildirimi', () => {
    /** [today]'de üreticiyi sırayla çalıştırır; hepsi geri alınır. */
    const inTransaction = async (
      body: (runOn: (today: string) => Promise<number>) => Promise<void>,
    ) => {
      await pg.query('begin');
      try {
        await pg.query('delete from public.notifications');
        await body(async (today) => {
          await pg.query(`create or replace function public.app_local_date()
            returns date language sql stable as $$ select date '${today}' $$`);
          const { rows } = await pg.query<{ n: number }>(
            'select public.enqueue_lesson_day_off_notifications() as n',
          );
          return rows[0].n;
        });
      } finally {
        await pg.query('rollback');
      }
    };
    const rowsOf = async () =>
      (
        await pg.query<{
          recipient_id: string;
          params: Record<string, string>;
        }>(
          "select recipient_id, params from public.notifications where type = 'lesson_day_off' order by params->>'date'",
        )
      ).rows;

    it('tatilden bir gün önce aktif veliye bir kez, sonraki dersle', () =>
      inTransaction(async (runOn) => {
        // Okul B'nin velisi de aynı tatili duyar.
        expect(await runOn('2027-04-22')).toBe(2);
        expect(await runOn('2027-04-22')).toBe(0);
        const mine = (await rowsOf()).filter(
          (r) => r.recipient_id === USERS.a.parent,
        );
        expect(mine).toHaveLength(1);
        expect(mine[0].params).toMatchObject({
          athlete_id: ATHLETES.deniz,
          date: '2027-04-23',
          reason_code: 'national_sovereignty',
          next_date: '2027-04-24',
        });
        // Ders olan günden önce bildirim yok.
        expect(await runOn('2027-04-23')).toBe(0);
      }));

    it('uzun arada tekrarlanmaz; ara uzarsa yeniden haber verilir', () =>
      inTransaction(async (runOn) => {
        await pg.query(
          `insert into public.school_calendar_events (school_id, kind, start_date, end_date)
           values ($1, 'closure', '2027-01-18', '2027-01-20')`,
          [SCHOOL_A],
        );
        expect(await runOn('2027-01-17')).toBe(1);
        expect((await rowsOf())[0].params).toMatchObject({
          reason_code: 'closure',
          next_date: '2027-01-21',
        });
        expect(await runOn('2027-01-18')).toBe(0);
        expect(await runOn('2027-01-19')).toBe(0);
        await pg.query(
          "update public.school_calendar_events set end_date = '2027-01-22'",
        );
        expect(await runOn('2027-01-20')).toBe(1);
        expect((await rowsOf()).at(-1)?.params.next_date).toBe('2027-01-23');
      }));

    it('istemci üreticiyi ve tabloyu kullanamaz', async () => {
      for (const role of ['anon', 'authenticated']) {
        const { rows } = await pg.query<{ f: boolean; t: boolean }>(
          `select has_function_privilege($1, 'public.enqueue_lesson_day_off_notifications()', 'execute') as f,
                  has_table_privilege($1, 'public.school_calendar_events', 'select,insert,update,delete') as t`,
          [role],
        );
        expect(rows[0]).toEqual({ f: false, t: false });
      }
    });
  });
});
