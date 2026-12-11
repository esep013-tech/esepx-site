-- Подарок роботов пользователю: по почте или телефону, выбор роботов, дата (решение Жанны 11.12.2026,
-- карточка docs/tasks/2026-12-11-podarok-robotov.md). «Управление → Оплаты → Подарки».
-- Ответы Жанны 11.12.2026: 1) незарегистрированному — только по почте (ожидающий подарок, применяется при первом входе
-- с подтверждённой почтой); по телефону — только поиск уже зарегистрированных; 2) «Подарок ESEP до …» видит только владелец
-- фирмы (получатель подарка), остальные люди фирмы — «Оплачено до …»; 3) «Отменить» — уже поставленные даты дорабатывают
-- до конца, подарок перестаёт действовать на новых роботов и фирмы.
-- Одна функция «действует ли подарок на этого робота» — private.user_gift_until; её зовут user_gift_fill, paid_until_suggest,
-- pay_guard, pay_keep_gift_check, user_gift_owner_change (правка вставкой по опоре: тела в базах могли разойтись — не нашлась
-- опора → след private.settings 'schema_warn:podarok_robotov:<функция>' в «Управление → Ошибки», файл не падает).
-- Без DROP. Данные клиентов не меняются: у существующих подарков robot_ids = null — «все роботы, в том числе будущие».

-- ---------- набор роботов подарка ----------
alter table public.user_gifts add column if not exists robot_ids uuid[];   -- null — все роботы, в том числе будущие

-- действует ли подарок владельца фирмы на этого робота: дата подарка или null.
-- p_robot = null (например, «Сделать платным» по всей фирме) — только подарок на все роботы.
create or replace function private.user_gift_until(p_company uuid, p_robot uuid)
returns date language sql stable security definer set search_path = '' as $$
  select g.paid_until from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = p_company and g.paid_until >= (now() at time zone 'Asia/Almaty')::date
     and (g.robot_ids is null or (p_robot is not null and p_robot = any(g.robot_ids)));
$$;
revoke all on function private.user_gift_until(uuid, uuid) from public, anon, authenticated;

-- ---------- ожидающие подарки (незарегистрированным, только по почте) ----------
create table if not exists private.user_gift_pending (
  id bigint generated always as identity primary key,
  email text not null,                 -- в нижнем регистре
  robot_ids uuid[],                    -- null — все роботы, в том числе будущие
  paid_until date not null,
  note text,
  set_by uuid,
  set_at timestamptz not null default now(),
  claimed_user uuid,
  claimed_at timestamptz,
  cancelled_by uuid,
  cancelled_at timestamptz
);
alter table private.user_gift_pending enable row level security;
revoke all on private.user_gift_pending from public, anon, authenticated;
create unique index if not exists user_gift_pending_open on private.user_gift_pending (email)
  where claimed_at is null and cancelled_at is null;

-- ---------- правка пяти функций по опоре: подарок действует только на свои роботы ----------
do $mig$
declare p record; d text; d2 text; err text; n integer; pat text;
begin
  for p in select * from (values
    ('private', 'user_gift_fill', 1,
     $a$  select g.paid_until into v_until
    from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = new.company_id and g.paid_until >= v_today;$a$,
     $b$  v_until := private.user_gift_until(new.company_id, new.robot_id);   -- подарок пользователю — только на свои роботы (20261212_podarok_robotov.sql)$b$),
    ('private', 'paid_until_suggest', 1,
     $a$  select g.paid_until into d from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = p_company and g.paid_until >= v_today;$a$,
     $b$  d := private.user_gift_until(p_company, p_robot);   -- подарок пользователю — только на свои роботы (20261212_podarok_robotov.sql)$b$),
    ('private', 'pay_guard', 1,
     $a$exists (select 1 from public.companies c join public.user_gifts g on g.user_id = c.owner_id
                                                            where c.id = new.company_id and g.paid_until >= v_today)$a$,
     $b$private.user_gift_until(new.company_id, new.robot_id) is not null$b$),
    ('private', 'pay_keep_gift_check', 1,
     $a$  select g.paid_until into v_cur from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = new.company_id and g.paid_until >= v_today;$a$,
     $b$  v_cur := private.user_gift_until(new.company_id, new.robot_id);   -- подарок пользователю — только на свои роботы (20261212_podarok_robotov.sql)$b$),
    ('private', 'user_gift_owner_change', 2,
     $a$if v_new is not null and v_new > v_to then v_to := v_new; end if;$a$,
     $b$v_new := private.user_gift_until(new.id, r.robot_id);   -- подарок нового владельца — только на свои роботы
    if v_new is not null and v_new > v_to then v_to := v_new; end if;$b$)
  ) v(sch, fn, cnt, a, b) loop
    err := null;
    select pg_get_functiondef(pr.oid) into d from pg_proc pr join pg_namespace ns on ns.oid = pr.pronamespace
     where ns.nspname = p.sch and pr.proname = p.fn limit 1;
    if d is null then err := 'функция не найдена';
    elsif position('user_gift_until(' in d) = 0 then
      -- опора без учёта пробелов и переносов (отступ строки остаётся прежним)
      pat := regexp_replace(regexp_replace(btrim(p.a, E' \n'), '([.^$*+?()\[\]{}|\\])', '\\\1', 'g'), '\s+', '\\s+', 'g');
      select count(*) into n from regexp_matches(d, pat, 'g');
      if n <> p.cnt then err := 'опора встречается ' || n || ' раз (ждали ' || p.cnt || ')';
      else
        d2 := regexp_replace(d, pat, btrim(p.b, E' \n'), 'g');
        begin execute d2;
        exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
      end if;
    end if;
    select pg_get_functiondef(pr.oid) into d from pg_proc pr join pg_namespace ns on ns.oid = pr.pronamespace
     where ns.nspname = p.sch and pr.proname = p.fn limit 1;
    if d is null or position('user_gift_until(' in d) = 0 then
      insert into private.settings (k, v) values ('schema_warn:podarok_robotov:' || p.fn,
        to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261212_podarok_robotov.sql: ' || p.sch || '.' || p.fn || ' — '
          || coalesce(err, 'правки нет в теле функции') || ' — подарок пользователю действует на всех роботов, а не на выбранных')
      on conflict (k) do update set v = excluded.v;
      raise notice '%: правки нет — %', p.fn, coalesce(err, 'правки нет');
    else
      delete from private.settings where k = 'schema_warn:podarok_robotov:' || p.fn;
    end if;
  end loop;
end $mig$;

-- ---------- поставить дату подарка роботам фирм пользователя ----------
-- Цикл — из admin_user_gift_set (20261209_buhgalter_podarok_2.sql) + отбор роботов набора: только где даты нет или она раньше
-- подарочной; пробные и подарочные контролёры — как есть; фирме — сообщение «Роботы оплачены до …».
create or replace function private.user_gift_apply(p_user uuid, p_date date, p_robots uuid[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c record; r record; n_f integer := 0; n_r integer := 0; v_back boolean; names text[]; v_days integer;
begin
  select coalesce(max(remind_days), 7) into v_days from public.pay_settings where id = 1;
  for c in select id, name from public.companies where owner_id = p_user and archived_at is null order by name loop
    n_f := n_f + 1; names := '{}';
    for r in select cr.robot_id, cr.paid_until, cr.paid_off_at, cr.enabled, rb.name
               from public.company_robots cr join public.robots rb on rb.id = cr.robot_id
              where cr.company_id = c.id and not cr.gift and not cr.is_trial and (cr.paid_until is null or cr.paid_until < p_date)
                and (p_robots is null or cr.robot_id = any(p_robots))
              order by rb.sort_order loop
      v_back := r.paid_off_at is not null;
      update public.company_robots
         set paid_until = p_date, paid_warned7_at = null, paid_warned1_at = null,
             enabled = case when v_back then true else enabled end,
             paid_off_at = case when v_back then null else paid_off_at end
       where company_id = c.id and robot_id = r.robot_id;
      perform private.pay_log('paid_until_edit', c.id, r.robot_id, jsonb_build_object('paid_until', r.paid_until),
                              jsonb_build_object('paid_until', p_date, 'user_gift', true) || case when v_back then jsonb_build_object('resumed', true) else '{}'::jsonb end);
      if r.enabled or v_back then names := names || r.name; end if;
      n_r := n_r + 1;
    end loop;
    if array_length(names, 1) > 0 then
      insert into public.events(company_id, title, body, severity, status, details)
      values (c.id, 'Роботы оплачены до ' || to_char(p_date, 'DD.MM.YYYY'),
              'Подписка на роботов по фирме «' || c.name || '» оплачена до ' || to_char(p_date, 'DD.MM.YYYY') || ': ' || array_to_string(names, ', ') || '. '
                || 'За ' || v_days || ' дн. до конца придёт напоминание. Дата — во вкладке «Роботы и отчёты».',
              'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'paid', 'paid_until', p_date));
    end if;
  end loop;
  return jsonb_build_object('firms', n_f, 'robots', n_r);
end $$;
revoke all on function private.user_gift_apply(uuid, date, uuid[]) from public, anon, authenticated;

-- набор роботов: null — все; пустой — ошибка; только существующие роботы, без повторов
create or replace function private.user_gift_robots_check(p_robots uuid[])
returns uuid[] language plpgsql stable security definer set search_path = '' as $$
declare v uuid[];
begin
  if p_robots is null then return null; end if;
  select array_agg(distinct x) into v from unnest(p_robots) x where x is not null;
  if v is null then raise exception 'Отметьте роботов, которых дарите'; end if;
  if exists (select 1 from unnest(v) x where not exists (select 1 from public.robots rb where rb.id = x)) then raise exception 'Робот не найден'; end if;
  return v;
end $$;
revoke all on function private.user_gift_robots_check(uuid[]) from public, anon, authenticated;

-- названия роботов набора для журнала («все» — null)
create or replace function private.user_gift_robot_names(p_robots uuid[])
returns text language sql stable security definer set search_path = '' as $$
  select case when p_robots is null then null else (select string_agg(rb.name, ', ' order by rb.sort_order) from public.robots rb where rb.id = any(p_robots)) end;
$$;
revoke all on function private.user_gift_robot_names(uuid[]) from public, anon, authenticated;

-- ---------- предпросмотр: сколько подключений получат дату (новая подпись с набором роботов; прежняя остаётся) ----------
create or replace function public.admin_user_gift_preview(p_user uuid, p_date date, p_robots uuid[])
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return (select jsonb_build_object(
      'firms', (select count(*) from public.companies c where c.owner_id = p_user and c.archived_at is null),
      'set', count(*) filter (where not cr.is_trial and (cr.paid_until is null or cr.paid_until < p_date)),
      'later', count(*) filter (where not cr.is_trial and cr.paid_until >= p_date),
      'trial', count(*) filter (where cr.is_trial))
    from public.company_robots cr join public.companies c on c.id = cr.company_id
   where c.owner_id = p_user and c.archived_at is null and not cr.gift
     and (p_robots is null or cr.robot_id = any(p_robots)));
end $$;
revoke all on function public.admin_user_gift_preview(uuid, date, uuid[]) from public, anon;
grant execute on function public.admin_user_gift_preview(uuid, date, uuid[]) to authenticated;

-- ---------- выдать / продлить / изменить роботов / отменить (p_date = null) ----------
-- Тело — из admin_user_gift_set (20261209_buhgalter_podarok_2.sql) + набор роботов. Выпавшие из набора роботы и отмена:
-- уже поставленные даты остаются до конца (ответ Жанны 11.12.2026 на вопрос 3), подарок только перестаёт действовать на новых.
create or replace function public.admin_user_gift_set(p_user uuid, p_date date, p_note text, p_robots uuid[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; g record; v_who text; v_note text := nullif(btrim(coalesce(p_note, '')), '');
        v_robots uuid[]; res jsonb; v_kind text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select coalesce(nullif(full_name, ''), email) into v_who from public.profiles where id = p_user;
  if v_who is null then raise exception 'Пользователь не найден'; end if;
  if p_date is not null and (p_date < v_today or p_date > v_today + 1100) then raise exception 'Проверьте дату «Подарок до»: не раньше сегодня и не дальше трёх лет'; end if;
  select * into g from public.user_gifts where user_id = p_user;
  if p_date is null then
    delete from public.user_gifts where user_id = p_user;
    if g.user_id is not null then
      perform private.pay_log('user_gift', null, null, jsonb_build_object('paid_until', g.paid_until, 'note', g.note, 'robot_ids', g.robot_ids, 'robot_names', private.user_gift_robot_names(g.robot_ids)),
                              jsonb_build_object('user_id', p_user, 'user', v_who, 'paid_until', null, 'kind', 'cancel'));
    end if;
    return jsonb_build_object('firms', 0, 'robots', 0, 'removed', g.user_id is not null);
  end if;
  v_robots := private.user_gift_robots_check(p_robots);
  v_kind := case when g.user_id is null or g.paid_until < v_today then 'set'
                 when g.robot_ids is distinct from v_robots and g.paid_until = p_date then 'robots'
                 when g.robot_ids is distinct from v_robots then 'change'
                 else 'extend' end;
  insert into public.user_gifts(user_id, paid_until, note, set_by, set_at, robot_ids)
  values (p_user, p_date, v_note, auth.uid(), now(), v_robots)
  on conflict (user_id) do update set paid_until = excluded.paid_until, note = excluded.note, set_by = excluded.set_by, set_at = excluded.set_at, robot_ids = excluded.robot_ids;
  res := private.user_gift_apply(p_user, p_date, v_robots);
  perform private.pay_log('user_gift', null, null,
                          case when g.user_id is not null then jsonb_build_object('paid_until', g.paid_until, 'note', g.note, 'robot_ids', g.robot_ids, 'robot_names', private.user_gift_robot_names(g.robot_ids)) end,
                          jsonb_build_object('user_id', p_user, 'user', v_who, 'paid_until', p_date, 'note', v_note, 'firms', res->'firms', 'robots', res->'robots',
                                             'robot_ids', v_robots, 'robot_names', private.user_gift_robot_names(v_robots), 'kind', v_kind));
  return res;
end $$;
revoke all on function public.admin_user_gift_set(uuid, date, text, uuid[]) from public, anon;
grant execute on function public.admin_user_gift_set(uuid, date, text, uuid[]) to authenticated;

-- прежний вызов (кабинет до этой версии): тот же подарок с прежним набором роботов
create or replace function public.admin_user_gift_set(p_user uuid, p_date date, p_note text default 'подарок')
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return public.admin_user_gift_set(p_user, p_date, p_note, (select g.robot_ids from public.user_gifts g where g.user_id = p_user));
end $$;

create or replace function public.admin_user_gift_cancel(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return public.admin_user_gift_set(p_user, null, null, null);
end $$;
revoke all on function public.admin_user_gift_cancel(uuid) from public, anon;
grant execute on function public.admin_user_gift_cancel(uuid) to authenticated;

-- ---------- поиск пользователя по почте или телефону ----------
-- Телефон — через private.phone_norm (любой вид: 8 777…, +7 (777)…), по profiles.phone и private.user_phone. Номер наружу не отдаётся.
create or replace function public.admin_user_find(p_query text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare q text := btrim(coalesce(p_query, '')); v_ph text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if length(q) < 3 then return '[]'::jsonb; end if;
  v_ph := case when position('@' in q) = 0 then private.phone_norm(q) end;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', p.id, 'name', p.full_name, 'email', p.email,
      'firms', (select count(*) from public.companies c where c.owner_id = p.id and c.archived_at is null),
      'gift', (select jsonb_build_object('paid_until', g.paid_until, 'note', g.note, 'robot_ids', g.robot_ids) from public.user_gifts g where g.user_id = p.id))
      order by coalesce(nullif(p.full_name, ''), p.email))
    from (select p.* from public.profiles p
           where (position('@' in q) > 0 and lower(p.email) like '%' || lower(q) || '%')
              or (v_ph is not null and (private.phone_norm(p.phone) = v_ph
                                        or exists (select 1 from private.user_phone up where up.user_id = p.id and private.phone_norm(up.phone) = v_ph)))
           limit 20) p), '[]'::jsonb);
end $$;
revoke all on function public.admin_user_find(text) from public, anon;
grant execute on function public.admin_user_find(text) to authenticated;

-- ---------- ожидающий подарок по почте ----------
create or replace function public.admin_gift_pending_set(p_email text, p_date date, p_note text, p_robots uuid[])
returns bigint language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; v_email text := lower(btrim(coalesce(p_email, '')));
        v_note text := nullif(btrim(coalesce(p_note, '')), ''); v_robots uuid[]; o record; v_id bigint;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Подарок тому, кого ещё нет в кабинете, — только по почте: проверьте адрес'; end if;
  if exists (select 1 from public.profiles p where lower(p.email) = v_email) then
    raise exception 'Пользователь с этой почтой уже есть в кабинете — подарок выдаётся ему: найдите его по почте';
  end if;
  if p_date is null or p_date < v_today or p_date > v_today + 1100 then raise exception 'Проверьте дату «Подарок до»: не раньше сегодня и не дальше трёх лет'; end if;
  v_robots := private.user_gift_robots_check(p_robots);
  select * into o from private.user_gift_pending where email = v_email and claimed_at is null and cancelled_at is null for update;
  if o.id is not null then
    update private.user_gift_pending set robot_ids = v_robots, paid_until = p_date, note = v_note, set_by = auth.uid(), set_at = now() where id = o.id;
    v_id := o.id;
  else
    insert into private.user_gift_pending(email, robot_ids, paid_until, note, set_by) values (v_email, v_robots, p_date, v_note, auth.uid()) returning id into v_id;
  end if;
  perform private.pay_log('user_gift', null, null,
                          case when o.id is not null then jsonb_build_object('paid_until', o.paid_until, 'note', o.note, 'robot_ids', o.robot_ids, 'robot_names', private.user_gift_robot_names(o.robot_ids)) end,
                          jsonb_build_object('email', v_email, 'pending', true, 'paid_until', p_date, 'note', v_note,
                                             'robot_ids', v_robots, 'robot_names', private.user_gift_robot_names(v_robots), 'kind', case when o.id is null then 'set' else 'extend' end));
  return v_id;
end $$;
revoke all on function public.admin_gift_pending_set(text, date, text, uuid[]) from public, anon;
grant execute on function public.admin_gift_pending_set(text, date, text, uuid[]) to authenticated;

create or replace function public.admin_gift_pending_cancel(p_id bigint)
returns boolean language plpgsql security definer set search_path = '' as $$
declare o record;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  update private.user_gift_pending set cancelled_at = now(), cancelled_by = auth.uid()
   where id = p_id and claimed_at is null and cancelled_at is null returning * into o;
  if o.id is null then return false; end if;
  perform private.pay_log('user_gift', null, null, jsonb_build_object('paid_until', o.paid_until, 'note', o.note),
                          jsonb_build_object('email', o.email, 'pending', true, 'paid_until', null, 'kind', 'cancel'));
  return true;
end $$;
revoke all on function public.admin_gift_pending_cancel(bigint) from public, anon;
grant execute on function public.admin_gift_pending_cancel(bigint) to authenticated;

-- ---------- список для вкладки «Подарки» ----------
-- state: active — действует, ended — закончился, pending — ждёт регистрации, cancelled — отменён
create or replace function public.admin_gifts()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'robots', coalesce((select jsonb_agg(jsonb_build_object('id', rb.id, 'name', rb.name) order by rb.sort_order) from public.robots rb where rb.is_active), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(x order by x->>'sort' desc) from (
      -- подарки пользователям
      select jsonb_build_object('kind', 'user', 'user_id', g.user_id, 'name', p.full_name, 'email', p.email, 'robot_ids', g.robot_ids,
               'paid_until', g.paid_until, 'note', g.note, 'set_by', sp.full_name, 'set_at', g.set_at,
               'firms', (select count(*) from public.companies c where c.owner_id = g.user_id and c.archived_at is null),
               'state', case when g.paid_until >= v_today then 'active' else 'ended' end, 'sort', g.set_at) as x
        from public.user_gifts g left join public.profiles p on p.id = g.user_id left join public.profiles sp on sp.id = g.set_by
      union all
      -- ожидающие регистрации и отменённые ожидающие (применённые — уже в подарках пользователей)
      select jsonb_build_object('kind', 'pending', 'id', w.id, 'email', w.email, 'robot_ids', w.robot_ids, 'paid_until', w.paid_until, 'note', w.note,
               'set_by', sp.full_name, 'set_at', w.set_at, 'cancelled_at', w.cancelled_at, 'cancelled_by', cp.full_name,
               'state', case when w.cancelled_at is not null then 'cancelled' when w.paid_until < v_today then 'ended' else 'pending' end,
               'sort', coalesce(w.cancelled_at, w.set_at))
        from private.user_gift_pending w left join public.profiles sp on sp.id = w.set_by left join public.profiles cp on cp.id = w.cancelled_by
       where w.claimed_at is null
      union all
      -- отменённые подарки пользователям (по журналу), если нового подарка нет
      select jsonb_build_object('kind', 'user', 'user_id', l.uid, 'name', p.full_name, 'email', p.email, 'robot_ids', l.before->'robot_ids',
               'paid_until', l.before->>'paid_until', 'note', l.before->>'note', 'cancelled_at', l.at, 'cancelled_by', cp.full_name,
               'firms', (select count(*) from public.companies c where c.owner_id = l.uid and c.archived_at is null),
               'state', 'cancelled', 'sort', l.at)
        from (select distinct on (pl.after->>'user_id') (pl.after->>'user_id')::uuid as uid, pl.at, pl.before, pl.after, pl.user_id
                from public.pay_log pl where pl.action = 'user_gift' and pl.after ? 'user_id'
               order by pl.after->>'user_id', pl.id desc) l
        left join public.profiles p on p.id = l.uid left join public.profiles cp on cp.id = l.user_id
       where l.after->>'paid_until' is null and l.before is not null
         and not exists (select 1 from public.user_gifts g where g.user_id = l.uid)) s), '[]'::jsonb));
end $$;
revoke all on function public.admin_gifts() from public, anon;
grant execute on function public.admin_gifts() to authenticated;

-- ---------- при входе: ожидающий подарок по подтверждённой почте → подарок пользователю ----------
-- Свой подарок уже действует — более поздняя дата и объединение роботов («все» побеждает). Повторный вызов ничего не делает.
create or replace function public.claim_my_gifts()
returns integer language plpgsql security definer set search_path = '' as $$
declare v_email text; v_today date := (now() at time zone 'Asia/Almaty')::date; w record; g record; v_date date; v_robots uuid[]; v_who text; res jsonb; n integer := 0;
begin
  if auth.uid() is null then return 0; end if;
  select lower(u.email) into v_email from auth.users u where u.id = auth.uid() and u.email_confirmed_at is not null;
  if v_email is null then return 0; end if;
  for w in select * from private.user_gift_pending where email = v_email and claimed_at is null and cancelled_at is null and paid_until >= v_today for update loop
    select * into g from public.user_gifts where user_id = auth.uid() and paid_until >= v_today;
    if g.user_id is null then v_date := w.paid_until; v_robots := w.robot_ids;
    else
      v_date := greatest(g.paid_until, w.paid_until);
      v_robots := case when g.robot_ids is null or w.robot_ids is null then null
                       else (select array_agg(distinct x) from unnest(g.robot_ids || w.robot_ids) x) end;
    end if;
    insert into public.user_gifts(user_id, paid_until, note, set_by, set_at, robot_ids)
    values (auth.uid(), v_date, w.note, w.set_by, now(), v_robots)
    on conflict (user_id) do update set paid_until = excluded.paid_until, note = excluded.note, set_by = excluded.set_by, set_at = excluded.set_at, robot_ids = excluded.robot_ids;
    update private.user_gift_pending set claimed_user = auth.uid(), claimed_at = now() where id = w.id;
    res := private.user_gift_apply(auth.uid(), v_date, v_robots);
    select coalesce(nullif(full_name, ''), email) into v_who from public.profiles where id = auth.uid();
    perform private.pay_log('user_gift', null, null,
                            case when g.user_id is not null then jsonb_build_object('paid_until', g.paid_until, 'note', g.note, 'robot_ids', g.robot_ids) end,
                            jsonb_build_object('user_id', auth.uid(), 'user', v_who, 'email', w.email, 'paid_until', v_date, 'note', w.note, 'firms', res->'firms', 'robots', res->'robots',
                                               'robot_ids', v_robots, 'robot_names', private.user_gift_robot_names(v_robots), 'kind', 'claimed', 'pending_id', w.id));
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.claim_my_gifts() from public, anon;
grant execute on function public.claim_my_gifts() to authenticated;

-- ---------- «Подарок ESEP до …» — только владельцу фирмы (получателю подарка) ----------
-- Роботы фирм, где вошедший — владелец, чья текущая «Оплачено до» поставлена подарком пользователю (то же правило, что при передаче фирмы).
-- p_company = null — все его фирмы («Оплата»). Остальные люди фирмы получают пустой список и видят «Оплачено до …».
create or replace function public.my_gift_robots(p_company uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('company_id', cr.company_id, 'robot_id', cr.robot_id, 'paid_until', cr.paid_until))
    from public.company_robots cr join public.companies c on c.id = cr.company_id
   where c.owner_id = auth.uid() and c.archived_at is null and (p_company is null or c.id = p_company)
     and not cr.gift and not cr.is_trial and cr.paid_until is not null
     and (select o.is_gift from private.user_gift_origin(cr.company_id, cr.robot_id, cr.paid_until) o)), '[]'::jsonb);
end $$;
revoke all on function public.my_gift_robots(uuid) from public, anon;
grant execute on function public.my_gift_robots(uuid) to authenticated;
