-- לוח סלוטי מיקוד: טבלאות ופונקציות. גרסה 2: קישור אישי לכל אחד.
-- הדפדפן לא ניגש לטבלאות ישירות. כל קריאה עוברת דרך פונקציה שבודקת את הקוד שבקישור.
-- שלושה סוגי כניסה:
--   מנהל הלוח  (קוד המנהל ב־fs_settings): רואה הכול, מנהל אנשים, קישורים, מיקומים ושעות.
--   צוות       (קישור אישי ב־fs_people, role = team): רואה את כל היועצות ומסמן סלוטים כנתפסו. השם שלו נרשם על כל שריון.
--   יועצת      (קישור אישי ב־fs_people, role = consultant): רואה ומעדכנת רק את הסלוטים שלה.
-- חסימת שעות (fs_blocks): מנהל הלוח ומי שסומן "חוסם שעות" (can_block) חוסמים שעות קבועות בשבוע או תאריך אחד.
--   בשעה חסומה אי אפשר לפתוח סלוט ואי אפשר לשריין.
-- הרצה: Supabase → SQL Editor → להדביק את כל הקובץ → Run. אפשר להריץ שוב בלי נזק.

create table if not exists public.fs_settings (
  id int primary key default 1 check (id = 1),
  admin_code text not null,
  admin_name text not null default 'איציק',
  config jsonb not null default '{}'::jsonb
);

create table if not exists public.fs_people (
  id text primary key,
  role text not null check (role in ('consultant', 'team')),
  name text not null,
  color int not null default 0,
  sort int not null default 0,
  token text not null unique default encode(extensions.gen_random_bytes(12), 'hex'),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.fs_slots (
  id text primary key,
  date date not null,
  time text not null check (time ~ '^\d{2}:\d{2}$'),
  consultant_id text not null,
  consultant_name text not null default '',
  location text not null default '',
  status text not null default 'open' check (status in ('open', 'booked')),
  client_name text not null default '',
  client_phone text not null default '',
  client_notes text not null default '',
  booked_by text,
  booked_by_id text,
  booked_at timestamptz,
  created_by text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists fs_slots_date_idx on public.fs_slots (date);
create index if not exists fs_slots_consultant_idx on public.fs_slots (consultant_id, date);

alter table public.fs_people add column if not exists can_block boolean not null default false;

-- חסימה היא או יום קבוע בשבוע (weekday, 0 = ראשון) או תאריך אחד (date). השעות: מ־start_time ועד לפני end_time
create table if not exists public.fs_blocks (
  id text primary key default encode(extensions.gen_random_bytes(6), 'hex'),
  weekday int check (weekday between 0 and 6),
  date date,
  start_time text not null check (start_time ~ '^\d{2}:\d{2}$'),
  end_time text not null check (end_time ~ '^\d{2}:\d{2}$'),
  title text not null default '',
  created_by text,
  created_at timestamptz not null default now(),
  check (end_time > start_time),
  check ((weekday is null) <> (date is null))
);

-- סנכרון יומן גוגל (16.12.2026): fs_busy מחזיק רק את הזמנים של אימון/ייעוץ עסקי ופגישת מיקוד. cal_sync = הסנכרון פעיל אצל היועצת הזו.
-- מנוע הסנכרון (בקשה ועיבוד) נמצא במיגרציה של הדשבורד הניהולי
-- יעד סלוטים לשבוע ולחודש (איציק, 16.12.2026)
alter table public.fs_people add column if not exists week_target int;
alter table public.fs_people add column if not exists month_target int;
alter table public.fs_people add column if not exists calendar_id text;
alter table public.fs_people add column if not exists cal_sync boolean not null default false;
create table if not exists public.fs_busy (
  consultant_id text not null,
  start_at timestamptz not null,
  end_at timestamptz not null,
  primary key (consultant_id, start_at, end_at)
);
alter table public.fs_busy enable row level security;
revoke all on public.fs_busy from anon, authenticated;

alter table public.fs_settings enable row level security;
alter table public.fs_people enable row level security;
alter table public.fs_slots enable row level security;
alter table public.fs_blocks enable row level security;
revoke all on public.fs_settings, public.fs_people, public.fs_slots, public.fs_blocks from anon, authenticated;

-- ---------- מי נכנס ----------
create or replace function public.fs_who(p_code text) returns json
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select json_build_object('role', 'admin', 'id', 'admin', 'name', admin_name, 'canBlock', true) from fs_settings where id = 1 and p_code = admin_code),
    (select json_build_object('role', role, 'id', id, 'name', name, 'canBlock', can_block) from fs_people where active and token = p_code))
$$;

create or replace function public.fs_require(p_code text, p_admin boolean default false) returns json
language plpgsql security definer set search_path = public as $$
declare v json := fs_who(p_code);
begin
  if v is null or (p_admin and v->>'role' <> 'admin') then
    perform pg_sleep(1);
    raise exception 'bad_code' using errcode = '28000';
  end if;
  return v;
end $$;

-- מזהה היועצת כשהנכנס הוא יועצת, אחרת null (רואה הכול)
create or replace function public.fs_mine(v json) returns text
language sql immutable as $$ select case when v->>'role' = 'consultant' then v->>'id' end $$;

-- האם השעה הזו בתאריך הזה חסומה
create or replace function public.fs_blocked(p_date date, p_time text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from fs_blocks b
    where (b.date = p_date or b.weekday = extract(dow from p_date)::int) and p_time >= b.start_time and p_time < b.end_time)
$$;

-- פגישת מיקוד נמשכת שעתיים: מחזיר את שעת הפגישה של אותה יועצת שמתחילה פחות משעתיים לפני או אחרי השעה הזו, או null
create or replace function public.fs_overlap(p_id text) returns text
language sql stable security definer set search_path = public as $$
  select min(b.time) from fs_slots s join fs_slots b
    on b.consultant_id = s.consultant_id and b.date = s.date and b.id <> s.id and b.status = 'booked'
   and abs(extract(epoch from (b.time::time - s.time::time))) < 7200
  where s.id = p_id
$$;

-- האם היועצת תפוסה ביומן שלה בשעתיים שמתחילות בשעה הזו
create or replace function public.fs_cal_busy(p_consultant text, p_date date, p_time text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from fs_people p join fs_busy b on b.consultant_id = p.id
    where p.id = p_consultant and p.cal_sync
      and b.start_at < ((p_date + p_time::time) at time zone 'Asia/Jerusalem') + interval '2 hours'
      and b.end_at > ((p_date + p_time::time) at time zone 'Asia/Jerusalem'))
$$;

create or replace function public.fs_login(p_code text) returns json
language plpgsql security definer set search_path = public as $$
begin
  return fs_require(p_code);
end $$;

-- ---------- קריאה ----------
create or replace function public.fs_load(p_code text, p_from date, p_to date) returns json
language plpgsql security definer set search_path = public as $$
declare me json := fs_require(p_code); mine text := fs_mine(me);
begin
  if p_to - p_from > 62 then raise exception 'range_too_long'; end if;
  return json_build_object(
    'me', me,
    'config', (select config - 'consultants' from fs_settings where id = 1),
    'consultants', coalesce((
      select json_agg(json_build_object('id', id, 'name', name, 'color', color, 'weekTarget', week_target, 'monthTarget', month_target) order by sort, created_at)
      from fs_people where role = 'consultant' and active and (mine is null or id = mine)), '[]'::json),
    'slots', coalesce((
      select json_agg(json_build_object(
        'id', id, 'date', to_char(date, 'YYYY-MM-DD'), 'time', time,
        'consultantId', consultant_id, 'consultantName', consultant_name, 'location', location,
        'status', status, 'calBusy', status = 'open' and fs_cal_busy(consultant_id, date, time),
        'client', json_build_object('name', client_name, 'phone', client_phone, 'notes', client_notes),
        'bookedBy', booked_by, 'bookedById', booked_by_id, 'bookedAt', booked_at))
      from fs_slots where date between p_from and p_to and (mine is null or consultant_id = mine)), '[]'::json),
    'blocks', coalesce((
      select json_agg(json_build_object('id', id, 'weekday', weekday, 'date', to_char(date, 'YYYY-MM-DD'),
                                        'start', start_time, 'end', end_time, 'title', title) order by start_time)
      from fs_blocks where date is null or date between p_from and p_to), '[]'::json));
end $$;

-- ---------- כתיבה ----------
-- יועצת יכולה לפתוח סלוטים רק לעצמה. צוות ומנהל יכולים לפתוח לכל יועצת.
create or replace function public.fs_add_slots(p_code text, p_slots jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare me json := fs_require(p_code); mine text := fs_mine(me); n int;
begin
  if jsonb_array_length(p_slots) > 300 then raise exception 'too_many'; end if;
  insert into fs_slots (id, date, time, consultant_id, consultant_name, location, created_by)
  select (s->>'date') || '_' || replace(s->>'time', ':', '') || '_' || p.id,
         (s->>'date')::date, s->>'time', p.id, p.name, left(coalesce(s->>'location', ''), 80), me->>'name'
  from jsonb_array_elements(p_slots) s
  join fs_people p on p.id = s->>'consultantId' and p.role = 'consultant' and p.active
  where (mine is null or p.id = mine) and not fs_blocked((s->>'date')::date, s->>'time')
  on conflict (id) do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.fs_remove_slots(p_code text, p_ids text[]) returns int
language plpgsql security definer set search_path = public as $$
declare me json := fs_require(p_code); mine text := fs_mine(me); n int;
begin
  delete from fs_slots where id = any (p_ids) and status = 'open' and (mine is null or consultant_id = mine);
  get diagnostics n = row_count;
  return n;
end $$;

-- השם של מי ששריין נלקח מהקישור שלו, לא ממה שהדפדפן שולח
create or replace function public.fs_book(p_code text, p_id text, p_name text, p_phone text,
                                          p_notes text, p_location text, p_edit boolean) returns json
language plpgsql security definer set search_path = public as $$
declare me json := fs_require(p_code); mine text := fs_mine(me); v_by text; v_status text; v_blocked boolean; v_at text;
begin
  -- שני שריונים חופפים בו־זמנית אצל אותה יועצת: השני מחכה לראשון
  perform pg_advisory_xact_lock(hashtext('fs_book:' || consultant_id || date::text)) from fs_slots where id = p_id;
  v_at := fs_overlap(p_id);
  update fs_slots set
    status = 'booked',
    client_name = left(coalesce(p_name, ''), 120),
    client_phone = left(coalesce(p_phone, ''), 40),
    client_notes = left(coalesce(p_notes, ''), 1000),
    location = coalesce(left(p_location, 80), location),
    booked_by = case when status = 'booked' then booked_by else me->>'name' end,
    booked_by_id = case when status = 'booked' then booked_by_id else me->>'id' end,
    booked_at = case when status = 'booked' then booked_at else now() end,
    updated_at = now()
  where id = p_id and (status = 'open' or p_edit) and (mine is null or consultant_id = mine)
    and (status = 'booked' or (v_at is null and not fs_blocked(date, time) and not fs_cal_busy(consultant_id, date, time)));
  if found then return json_build_object('ok', true); end if;
  select booked_by, status, fs_blocked(date, time) into v_by, v_status, v_blocked
  from fs_slots where id = p_id and (mine is null or consultant_id = mine);
  if not found then return json_build_object('ok', false, 'reason', 'gone'); end if;
  if v_status = 'open' and v_blocked then return json_build_object('ok', false, 'reason', 'blocked'); end if;
  if v_status = 'open' and v_at is not null then return json_build_object('ok', false, 'reason', 'overlap', 'at', v_at); end if;
  if v_status = 'open' then return json_build_object('ok', false, 'reason', 'calendar'); end if;
  return json_build_object('ok', false, 'reason', 'taken', 'by', v_by);
end $$;

create or replace function public.fs_unbook(p_code text, p_id text) returns void
language plpgsql security definer set search_path = public as $$
declare me json := fs_require(p_code); mine text := fs_mine(me);
begin
  update fs_slots set status = 'open', client_name = '', client_phone = '', client_notes = '',
    booked_by = null, booked_by_id = null, booked_at = null, updated_at = now()
  where id = p_id and (mine is null or consultant_id = mine);
end $$;

-- ---------- ניהול (מנהל הלוח בלבד) ----------
create or replace function public.fs_save_config(p_code text, p_config jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fs_require(p_code, true);
  update fs_settings set config = p_config - 'consultants' where id = 1;
end $$;

create or replace function public.fs_people_admin(p_code text) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform fs_require(p_code, true);
  return coalesce((
    select json_agg(json_build_object('id', id, 'role', role, 'name', name, 'color', color, 'sort', sort, 'token', token, 'canBlock', can_block)
                    order by role, sort, created_at)
    from fs_people where active), '[]'::json);
end $$;

-- שומר את רשימת האנשים: חדשים מקבלים קישור, מי שהוסר מהרשימה מושבת (הקישור שלו מפסיק לעבוד, הסלוטים שלו נשארים)
create or replace function public.fs_save_people(p_code text, p_people jsonb) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform fs_require(p_code, true);
  update fs_people set active = false
  where active and id not in (select x->>'id' from jsonb_array_elements(p_people) x where coalesce(x->>'id', '') <> '');
  update fs_people p set name = left(trim(x->>'name'), 60), color = coalesce((x->>'color')::int, p.color),
    sort = coalesce((x->>'sort')::int, p.sort),
    can_block = p.role = 'team' and coalesce((x->>'canBlock')::boolean, p.can_block)
  from jsonb_array_elements(p_people) x
  where p.id = x->>'id' and p.active and trim(coalesce(x->>'name', '')) <> '';
  insert into fs_people (id, role, name, color, sort, can_block)
  select left(x->>'role', 1) || encode(extensions.gen_random_bytes(4), 'hex'), x->>'role', left(trim(x->>'name'), 60),
         coalesce((x->>'color')::int, 0), coalesce((x->>'sort')::int, 0), x->>'role' = 'team' and coalesce((x->>'canBlock')::boolean, false)
  from jsonb_array_elements(p_people) x
  where coalesce(x->>'id', '') = '' and x->>'role' in ('consultant', 'team') and trim(coalesce(x->>'name', '')) <> '';
  return fs_people_admin(p_code);
end $$;

-- קישור חדש לאדם אחד. הקישור הקודם שלו מפסיק לעבוד מיד
create or replace function public.fs_reset_token(p_code text, p_id text) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform fs_require(p_code, true);
  update fs_people set token = encode(extensions.gen_random_bytes(12), 'hex') where id = p_id and active;
  return fs_people_admin(p_code);
end $$;

-- ---------- חסימת שעות (מנהל הלוח ומי שמסומן "חוסם שעות") ----------
create or replace function public.fs_require_block(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare me json := fs_require(p_code);
begin
  if not coalesce((me->>'canBlock')::boolean, false) then raise exception 'not_allowed' using errcode = '42501'; end if;
  return me;
end $$;

-- החסימות שעוד רלוונטיות: כל הקבועות, ותאריכים מהיום והלאה
create or replace function public.fs_blocks_list(p_code text) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform fs_require_block(p_code);
  return coalesce((
    select json_agg(json_build_object('id', id, 'weekday', weekday, 'date', to_char(date, 'YYYY-MM-DD'),
                                      'start', start_time, 'end', end_time, 'title', title, 'by', created_by)
                    order by date nulls first, weekday, start_time)
    from fs_blocks where date is null or date >= (now() at time zone 'Asia/Jerusalem')::date), '[]'::json);
end $$;

-- חסימה חדשה. סלוטים פנויים מהיום והלאה בשעות החסומות נמחקים. פגישות שכבר נקבעו נשארות, ומוחזרות כדי לטפל בהן
create or replace function public.fs_add_block(p_code text, p_weekday int, p_date date, p_start text, p_end text, p_title text) returns json
language plpgsql security definer set search_path = public as $$
declare me json := fs_require_block(p_code); b fs_blocks; today date := (now() at time zone 'Asia/Jerusalem')::date; n int;
begin
  insert into fs_blocks (weekday, date, start_time, end_time, title, created_by)
  values (case when p_date is null then p_weekday end, p_date, p_start, p_end, left(trim(coalesce(p_title, '')), 60), me->>'name')
  returning * into b;
  delete from fs_slots s where s.status = 'open' and s.date >= today
    and (s.date = b.date or extract(dow from s.date)::int = b.weekday) and s.time >= b.start_time and s.time < b.end_time;
  get diagnostics n = row_count;
  return json_build_object('blocks', fs_blocks_list(p_code), 'removed', n, 'booked', coalesce((
    select json_agg(json_build_object('date', to_char(s.date, 'YYYY-MM-DD'), 'time', s.time, 'consultantName', s.consultant_name,
                                      'client', s.client_name, 'bookedBy', s.booked_by) order by s.date, s.time)
    from fs_slots s where s.status = 'booked' and s.date >= today
      and (s.date = b.date or extract(dow from s.date)::int = b.weekday) and s.time >= b.start_time and s.time < b.end_time), '[]'::json));
end $$;

create or replace function public.fs_remove_block(p_code text, p_id text) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform fs_require_block(p_code);
  delete from fs_blocks where id = p_id;
  return fs_blocks_list(p_code);
end $$;

-- ---------- פגישות מהיומן, לסיכום החודשי (דורש את wk_rows של הדשבורד הניהולי) ----------
-- מערכת הסלוטים: פגישות המיקוד האמיתיות מהיומן, לסיכום השבועי והחודשי (איציק, 17.12.2026)
-- המקור הוא wk_rows, אותן פגישות שבדשבורד ובמייל של יום חמישי (בלי בוטלו, נדחו ונמחקו), ראשון עד חמישי.
-- יועצת מקבלת רק את הפגישות שלה, ובנוסף כמה פגישות יש לכולם בכל יום, בלי שמות.
create or replace function public.fs_meets(p_code text, p_from date, p_to date) returns json
language plpgsql stable security definer set search_path = public as $$
declare me json := fs_require(p_code); mine text := fs_mine(me);
begin
  if p_to - p_from > 62 then raise exception 'range_too_long'; end if;
  return (
    with m as (
      select r.person, r.consultant, r.st, r.at at time zone 'Asia/Jerusalem' t, p.id cid
      from generate_series(p_from - extract(dow from p_from)::int, p_to, interval '7 days') d
      cross join lateral wk_rows(d::date) r
      left join lateral (select id from fs_people where role = 'consultant' and name = r.consultant order by active desc limit 1) p on true
      where wk_counted(r.consultant) -- הפגישות של איציק לא נספרות (איציק, 15.12.2026)
        and (r.at at time zone 'Asia/Jerusalem')::date between p_from and p_to
    )
    select json_build_object(
      'days', coalesce((select json_object_agg(d, n) from (select to_char(t, 'YYYY-MM-DD') d, count(*) n from m group by 1) x), '{}'::json),
      'list', coalesce((select json_agg(json_build_object('date', to_char(t, 'YYYY-MM-DD'), 'time', to_char(t, 'HH24:MI'), 'person', coalesce(person, ''),
                'consultantId', cid, 'consultantName', coalesce(consultant, ''), 'st', st) order by t)
              from m where mine is null or cid = mine), '[]'::json)));
end $$;
revoke execute on function public.fs_meets(text, date, date) from public;
grant execute on function public.fs_meets(text, date, date) to anon, authenticated;

-- ---------- הרשאות: רק פונקציות ה־API פתוחות לדפדפן ----------
revoke execute on function public.fs_who(text), public.fs_require(text, boolean), public.fs_mine(json),
  public.fs_blocked(date, text), public.fs_overlap(text), public.fs_cal_busy(text, date, text), public.fs_require_block(text) from public, anon, authenticated;
revoke execute on function public.fs_login(text), public.fs_load(text, date, date), public.fs_add_slots(text, jsonb),
  public.fs_remove_slots(text, text[]), public.fs_book(text, text, text, text, text, text, boolean),
  public.fs_unbook(text, text), public.fs_save_config(text, jsonb), public.fs_people_admin(text),
  public.fs_save_people(text, jsonb), public.fs_reset_token(text, text),
  public.fs_blocks_list(text), public.fs_add_block(text, int, date, text, text, text), public.fs_remove_block(text, text) from public;
grant execute on function public.fs_login(text), public.fs_load(text, date, date), public.fs_add_slots(text, jsonb),
  public.fs_remove_slots(text, text[]), public.fs_book(text, text, text, text, text, text, boolean),
  public.fs_unbook(text, text), public.fs_save_config(text, jsonb), public.fs_people_admin(text),
  public.fs_save_people(text, jsonb), public.fs_reset_token(text, text),
  public.fs_blocks_list(text), public.fs_add_block(text, int, date, text, text, text), public.fs_remove_block(text, text) to anon, authenticated;
