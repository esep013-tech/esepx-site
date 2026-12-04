-- Telegram по согласию (карточка docs/tasks/2026-12-04-pomoshnik-bez-dannyh.md, П6; решения Жанны 04.12.2026 18:08).
-- 1. Выключатели private.settings: tg_clients (уведомления клиентам) и tg_admin (служебные администратору ESEP) — по умолчанию 'true'.
-- 2. Согласие на трансграничную передачу (ст. 16 Закона РК «О персональных данных и их защите»): public.tg_consents — кто, когда, по какой фирме, текст.
--    Без согласия получателя по фирме уведомления по этой фирме в Telegram не уходят (private.notify_target_firms — одно место для сообщений и сводок).
-- 3. Короткий номер фирмы (companies.short_no, «Фирма №12») и «Короткая метка для уведомлений» (companies.notify_label) — для служебных сообщений
--    администратору без названий фирм и людей. Метку задаёт администратор ESEP; ФИО, БИН/ИИН и название фирмы в ней нельзя — проверка при сохранении.
-- Применять одинаково в esep-test и esep-cabinet. Идемпотентно.

insert into private.settings (k, v) select 'tg_clients', 'true' where not exists (select 1 from private.settings where k = 'tg_clients');
insert into private.settings (k, v) select 'tg_admin', 'true' where not exists (select 1 from private.settings where k = 'tg_admin');

create or replace function private.tg_on(p_kind text)
 returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce((select lower(trim(s.v)) <> 'false' from private.settings s where s.k = case when p_kind = 'admin' then 'tg_admin' else 'tg_clients' end limit 1), true)
$$;
revoke all on function private.tg_on(text) from public, anon, authenticated;

-- ---------- короткий номер фирмы ----------
create sequence if not exists public.companies_short_no_seq;
alter table public.companies add column if not exists short_no int;
do $$ declare mx int; begin
  select coalesce(max(short_no), 0) into mx from public.companies;
  with x as (select id, mx + row_number() over (order by created_at, id) as n from public.companies where short_no is null)
  update public.companies c set short_no = x.n from x where x.id = c.id;
  perform setval('public.companies_short_no_seq', greatest((select coalesce(max(short_no), 0) from public.companies), 1));
end $$;
alter table public.companies alter column short_no set default nextval('public.companies_short_no_seq');
-- фирмы добавляют сами пользователи — им нужен доступ к счётчику
grant usage, select on sequence public.companies_short_no_seq to authenticated, service_role;
create unique index if not exists companies_short_no_uq on public.companies (short_no);

-- ---------- короткая метка для уведомлений ----------
alter table public.companies add column if not exists notify_label text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'companies_notify_label_len') then
    alter table public.companies add constraint companies_notify_label_len check (notify_label is null or char_length(notify_label) <= 40);
  end if;
end $$;

-- проверка метки: пусто — ок; иначе текст ошибки
create or replace function private.notify_label_problem(p_company uuid, p_label text)
 returns text language plpgsql stable security definer set search_path to '' as $$
declare v text := btrim(coalesce(p_label, '')); lv text; c record; w text;
begin
  if v = '' then return null; end if;
  lv := lower(v);
  if regexp_replace(v, '[\s.-]', '', 'g') ~ '\d{10,}' then return 'В метке не должно быть БИН/ИИН и длинных номеров'; end if;
  -- ФИО по виду: отчество, инициалы, фамилия с типичным окончанием
  if v ~ '[А-ЯЁӘҒҚҢӨҰҮҺІа-яёәғқңөұүһі]+(вич|вна|ична|улы|ұлы|кызы|қызы)([^а-яёәғқңөұүһі]|$)' then return 'В метке не должно быть ФИО (найдено отчество)'; end if;
  if v ~ '(^|[^А-ЯЁа-яё])[А-ЯЁӘҒҚҢӨҰҮҺІ]\.\s?[А-ЯЁӘҒҚҢӨҰҮҺІ]\.' then return 'В метке не должно быть ФИО (найдены инициалы)'; end if;
  if v ~ '(^|[^А-ЯЁа-яё])[А-ЯЁӘҒҚҢӨҰҮҺІ][а-яёәғқңөұүһі]+(ов|ев|ёв|ова|ева|ёва|ский|ская|цкий|цкая|енко|баев|баева)([^а-яёәғқңөұүһі]|$)' then
    return 'В метке не должно быть ФИО (похоже на фамилию). Используйте условное слово, например «Стройка» или «Магазин 2»'; end if;
  -- имена людей кабинета (участники этой фирмы) и руководитель / контактное лицо из реквизитов
  for w in
    select lower(x) from (
      select unnest(regexp_split_to_array(btrim(p.full_name), '\s+')) as x
        from public.memberships m join public.profiles p on p.id = m.user_id
       where m.company_id = p_company and coalesce(p.full_name, '') <> ''
      union all
      select unnest(regexp_split_to_array(btrim(coalesce(c2.requisites->'f'->>'dir_name', '') || ' ' || coalesce(c2.requisites->'f'->>'acc_name', '')), '\s+'))
        from public.companies c2 where c2.id = p_company
    ) s where char_length(x) >= 4
  loop
    if position(w in lv) > 0 then return 'В метке не должно быть имён и фамилий людей фирмы'; end if;
  end loop;
  -- название фирмы (без формы ТОО/ИП/АО и кавычек)
  select name, full_name into c from public.companies where id = p_company;
  for w in
    select lower(btrim(regexp_replace(regexp_replace(coalesce(x, ''), '[«»"“”„'']', ' ', 'g'), '^\s*(ТОО|АО|ИП|КХ|ФХ|ПК)\s+|\s+(ТОО|АО|ИП)\s*$', ' ', 'gi')))
      from unnest(array[c.name, c.full_name]) x
  loop
    if char_length(w) >= 4 and position(w in lv) > 0 then return 'В метке не должно быть названия фирмы — для этого и нужна метка'; end if;
  end loop;
  return null;
end $$;
revoke all on function private.notify_label_problem(uuid, text) from public, anon, authenticated;

create or replace function private.companies_notify_label_check()
 returns trigger language plpgsql security definer set search_path to '' as $$
declare why text;
begin
  if tg_op = 'UPDATE' and new.notify_label is not distinct from old.notify_label then return new; end if;
  new.notify_label := nullif(btrim(coalesce(new.notify_label, '')), '');
  -- метку задаёт только администратор ESEP (из кабинета — admin_set_notify_label); служебные операции без пользователя — можно
  if new.notify_label is not null and (select auth.uid()) is not null and not coalesce((select public.am_i_admin()), false) then
    raise exception 'Короткую метку для уведомлений задаёт администратор ESEP' using errcode = '42501';
  end if;
  why := private.notify_label_problem(new.id, new.notify_label);
  if why is not null then raise exception '%', why using errcode = '22023'; end if;
  return new;
end $$;
revoke all on function private.companies_notify_label_check() from public, anon, authenticated;
drop trigger if exists companies_notify_label_check on public.companies;
create trigger companies_notify_label_check before insert or update of notify_label on public.companies
  for each row execute function private.companies_notify_label_check();

-- задать метку: только администратор ESEP («Управление» → «Фирмы клиентов»)
create or replace function public.admin_set_notify_label(p_company uuid, p_label text)
 returns text language plpgsql security definer set search_path to '' as $$
declare v text := nullif(btrim(coalesce(p_label, '')), '');
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  update public.companies set notify_label = v where id = p_company;
  return v;
end $$;
revoke all on function public.admin_set_notify_label(uuid, text) from public, anon;
grant execute on function public.admin_set_notify_label(uuid, text) to authenticated;

-- как называть фирму в служебных сообщениях: «Фирма №12 «Стройка»»
create or replace function public.firm_ref(p_company uuid)
 returns text language sql stable security definer set search_path to '' as $$
  select 'Фирма №' || coalesce(c.short_no::text, '?') || coalesce(' «' || nullif(c.notify_label, '') || '»', '') from public.companies c where c.id = p_company
$$;
revoke all on function public.firm_ref(uuid) from public, anon, authenticated;
grant execute on function public.firm_ref(uuid) to service_role;

-- ---------- согласие на Telegram ----------
create table if not exists public.tg_consents (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  company_id uuid not null references public.companies(id) on delete cascade,
  consent_text text not null,
  given_at timestamptz not null default now(),
  revoked_at timestamptz
);
create index if not exists tg_consents_user_idx on public.tg_consents (user_id, company_id) where revoked_at is null;
alter table public.tg_consents enable row level security;
revoke all on public.tg_consents from anon, authenticated;
drop policy if exists tg_consents_own_read on public.tg_consents;
create policy tg_consents_own_read on public.tg_consents for select to authenticated using (user_id = (select auth.uid()));
grant select on public.tg_consents to authenticated;
-- запись — только функциями ниже

create or replace function private.tg_consent_text()
 returns text language sql immutable as $$
  select 'Согласен, что тексты отчётов будут проходить через серверы Telegram за пределами РК (ст. 16 Закона РК «О персональных данных и их защите»).'::text
$$;

create or replace function private.tg_consent_ok(p_user uuid, p_company uuid)
 returns boolean language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.tg_consents k where k.user_id = p_user and k.revoked_at is null and (p_company is null or k.company_id = p_company))
$$;
revoke all on function private.tg_consent_ok(uuid, uuid) from public, anon, authenticated;

-- для tg-send (служебный ключ): можно ли слать пользователю по фирме (p_company null — есть ли согласие хоть по одной)
create or replace function public.tg_user_ok(p_user uuid, p_company uuid default null)
 returns boolean language sql stable security definer set search_path to '' as $$
  select private.tg_on('clients') and private.tg_consent_ok(p_user, p_company)
$$;
revoke all on function public.tg_user_ok(uuid, uuid) from public, anon, authenticated;
grant execute on function public.tg_user_ok(uuid, uuid) to service_role;

-- состояние для кабинета: включён ли Telegram, есть ли подключённый Telegram, по каким фирмам нет согласия
create or replace function public.tg_consent_status()
 returns jsonb language sql stable security definer set search_path to '' as $$
  with me as (select (select auth.uid()) as uid),
  f as (select c.id, c.name from public.memberships m join public.companies c on c.id = m.company_id and c.archived_at is null, me where m.user_id = me.uid)
  select jsonb_build_object(
    'tg_on', private.tg_on('clients'),
    'text', private.tg_consent_text(),
    'has_tg', exists (select 1 from public.notify_targets t, me where t.owner_id = me.uid and t.enabled and t.channel = 'telegram')
              or exists (select 1 from public.profiles p, me where p.id = me.uid and btrim(coalesce(p.telegram_chat_id, '')) <> ''),
    'given', (select count(*) from public.tg_consents k, me where k.user_id = me.uid and k.revoked_at is null),
    'given_at', (select max(k.given_at) from public.tg_consents k, me where k.user_id = me.uid and k.revoked_at is null),
    'missing', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name) order by f.name) from f, me
                          where not private.tg_consent_ok(me.uid, f.id)), '[]'::jsonb))
$$;
revoke all on function public.tg_consent_status() from public, anon;
grant execute on function public.tg_consent_status() to authenticated;

-- дать согласие: по всем моим фирмам, где его ещё нет (или по выбранным)
create or replace function public.tg_consent_give(p_companies uuid[] default null)
 returns int language plpgsql security definer set search_path to '' as $$
declare me uuid := (select auth.uid()); n int;
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  insert into public.tg_consents(user_id, company_id, consent_text)
  select me, m.company_id, private.tg_consent_text()
    from public.memberships m join public.companies c on c.id = m.company_id and c.archived_at is null
   where m.user_id = me and (p_companies is null or m.company_id = any(p_companies))
     and not private.tg_consent_ok(me, m.company_id);
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.tg_consent_give(uuid[]) from public, anon;
grant execute on function public.tg_consent_give(uuid[]) to authenticated;

-- отозвать согласие: по всем фирмам; отправка в Telegram сразу прекращается
create or replace function public.tg_consent_revoke()
 returns int language plpgsql security definer set search_path to '' as $$
declare me uuid := (select auth.uid()); n int;
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  update public.tg_consents set revoked_at = now() where user_id = me and revoked_at is null;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.tg_consent_revoke() from public, anon;
grant execute on function public.tg_consent_revoke() to authenticated;

-- фирмы получателя: только те, где его хозяин состоит сейчас И дал согласие по фирме; Telegram клиентам выключен — пусто.
-- (то же, что в 20261119_notify_targets_and_digest.sql, плюс две проверки; отсюда берут фирмы и сообщения роботов, и сводки)
create or replace function private.notify_target_firms(t public.notify_targets) returns uuid[]
language sql stable security definer set search_path to '' as $$
  select coalesce(array_agg(c.id), '{}'::uuid[])
  from public.memberships m
  join public.companies c on c.id = m.company_id and c.archived_at is null
  where private.tg_on('clients')
    and private.tg_consent_ok(t.owner_id, c.id)
    and m.user_id = t.owner_id and (
    t.scope = 'all'
    or (t.scope = 'firms' and c.id = any(t.company_ids))
    or (t.scope = 'group' and case
      when t.group_key like 'c:%' then exists (
        select 1 from public.profiles p,
          jsonb_array_elements(case when jsonb_typeof(p.ui_prefs->'fgroups') = 'array' then p.ui_prefs->'fgroups' else '[]'::jsonb end) g
        where p.id = t.owner_id and g->>'id' = substr(t.group_key, 3) and jsonb_typeof(g->'ids') = 'array' and (g->'ids') ? c.id::text)
      when t.group_key = 'a:vat' then c.vat_payer is true
      when t.group_key = 'a:emp' then c.has_employees is true
      when t.group_key = 'a:susp' then coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null or c.reports_suspended_until >= (now() at time zone 'Asia/Almaty')::date)
      when t.group_key in ('a:too', 'a:ip') then (t.group_key = 'a:too') = (
        case when coalesce(c.name, '') ~* '^\s*(ип|индивидуальн)' or coalesce(c.full_name, '') ~* '^\s*индивидуальн' then false
             when coalesce(c.name, '') ~* '^\s*(тоо|ао|товарищ|акционер)' then true
             else coalesce(c.bin, '') ~ '^\d{4}[456]' end)
      when t.group_key like 't:%' then substr(t.group_key, 3) = any(coalesce(c.tags, '{}'::text[]))
      else false end)
  )
$$;
revoke all on function private.notify_target_firms(public.notify_targets) from public, anon, authenticated;

-- новое сообщение робота будит tg-send, только если Telegram клиентам включён и у кого-то из людей фирмы есть получатель и согласие по фирме
-- (то же, что в 20261119_notify_targets_and_digest.sql, плюс проверки; адрес функций — только functions_url: не задан — не вызываем)
create or replace function private.tg_notify_kick() returns trigger
language plpgsql security definer set search_path to '' as $function$
declare v_key text; v_cd date; v_url text;
begin
  if new.robot_id is null or new.status <> 'new' then return new; end if;
  if not private.tg_on('clients') then return new; end if;
  if exists (select 1 from public.robots r where r.id = new.robot_id and r.code = 'kn_monitoring') then
    v_cd := private.kn_cycle_day(new.company_id);
    if v_cd is not null
       and exists (select 1 from public.kn_cycle k where k.company_id = new.company_id and k.week = v_cd and k.notified_at is null)
       and not coalesce((public.kn_plan(new.company_id, false)->>'done')::boolean, false) then
      return new;
    end if;
  end if;
  if not exists (select 1 from public.memberships m join public.notify_targets t on t.owner_id = m.user_id
                 where m.company_id = new.company_id and t.enabled and t.mode <> 'none'
                   and private.tg_consent_ok(m.user_id, new.company_id)) then return new; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return new; end if;   -- адрес функций не задан — не вызываем (как promo_event_tg)
  perform net.http_post(
    url := v_url || '/tg-send',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('event_id', new.id),
    timeout_milliseconds := 5000);
  return new;
end $function$;

-- сводки: Telegram клиентам выключен — не будить (cron не удаляем)
create or replace function private.notify_digest_kick() returns int
language plpgsql security definer set search_path to '' as $$
declare nowl timestamp := now() at time zone 'Asia/Almaty'; d date := nowl::date; tm time := nowl::time; r record; v_key text; v_url text; n int := 0;
begin
  if not private.tg_on('clients') then return 0; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return 0; end if;   -- адрес функций не задан — не вызываем
  for r in update public.notify_targets set last_morning = d
    where enabled and morning is not null and tm >= morning and (tm - morning) < interval '3 hours' and (last_morning is null or last_morning < d)
      and private.tg_consent_ok(owner_id, null) returning id loop
    perform net.http_post(url := v_url || '/tg-send',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
      body := jsonb_build_object('digest', r.id, 'kind', 'morning'), timeout_milliseconds := 20000);
    n := n + 1;
  end loop;
  for r in update public.notify_targets set last_evening = d
    where enabled and evening is not null and tm >= evening and (tm - evening) < interval '3 hours' and (last_evening is null or last_evening < d)
      and private.tg_consent_ok(owner_id, null) returning id loop
    perform net.http_post(url := v_url || '/tg-send',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
      body := jsonb_build_object('digest', r.id, 'kind', 'evening'), timeout_milliseconds := 20000);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function private.notify_digest_kick() from public, anon, authenticated;

-- данные сводки: «отчётность к сдаче» — только строки с фирмой из согласованных, задачи — без фирм без согласия
-- (то же, что в 20261119_notify_targets_and_digest.sql, плюс эти отборы; фирмы f — уже только с согласием, notify_target_firms)
create or replace function public.notify_digest_data(p_target uuid, p_kind text) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare t public.notify_targets; f uuid[]; d date := (now() at time zone 'Asia/Almaty')::date;
  d0 timestamptz := (d::timestamp at time zone 'Asia/Almaty'); mine boolean; res jsonb; v jsonb;
begin
  select * into t from public.notify_targets where id = p_target;
  if not found or not t.enabled then return null; end if;
  if exists (select 1 from public.profiles p where p.id = t.owner_id and (p.blocked_at is not null or p.archived_at is not null)) then return null; end if;
  f := private.notify_target_firms(t);
  mine := exists (select 1 from public.profiles p where p.id = t.owner_id and btrim(coalesce(p.telegram_chat_id, '')) = t.address);
  res := jsonb_build_object('address', t.address, 'kind', p_kind, 'date', d, 'firms', coalesce(array_length(f, 1), 0), 'mine', mine);
  if coalesce(array_length(f, 1), 0) = 0 then return res; end if;

  -- неотработанные отчёты роботов по фирмам (только роботы, которые хозяину получателя доступны)
  select coalesce(jsonb_agg(x order by (x->>'crit')::int desc, (x->>'n')::int desc, x->>'name'), '[]'::jsonb) into v from (
    select jsonb_build_object('id', c.id, 'name', c.name, 'n', count(*), 'crit', count(*) filter (where e.severity::text = 'critical'),
      'titles', (array_agg(e.title order by (e.severity::text = 'critical') desc, e.created_at desc))[1:3]) x
    from public.events e
    join public.companies c on c.id = e.company_id
    join public.memberships m on m.company_id = e.company_id and m.user_id = t.owner_id
    where e.company_id = any(f) and e.status::text = 'new' and e.superseded_at is null and e.robot_id is not null
      and (m.role::text = 'owner' or m.robot_ids is null or e.robot_id = any(m.robot_ids))
    group by c.id, c.name) q;
  res := res || jsonb_build_object('open', v);

  if p_kind = 'morning' then
    select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'until', c.eds_valid_until) order by c.eds_valid_until), '[]'::jsonb) into v
    from public.companies c where c.id = any(f) and c.eds_valid_until is not null and c.eds_valid_until <= d + 14;
    res := res || jsonb_build_object('eds', v);
    if mine then
      -- отчётность к сдаче считается правами хозяина получателя
      perform set_config('request.jwt.claims', json_build_object('sub', t.owner_id, 'role', 'authenticated')::text, true);
      select coalesce(jsonb_agg(jsonb_build_object('title', a->>'title', 'name', i->>'name', 'due', i->>'due') order by i->>'due', a->>'title', i->>'name'), '[]'::jsonb) into v
      from jsonb_array_elements(coalesce(public.my_auto_tasks(), '[]'::jsonb)) a, jsonb_array_elements(coalesce(a->'items', '[]'::jsonb)) i
      where not coalesce((i->>'done')::boolean, false) and (i->>'due') is not null and (i->>'due')::date <= d + 3
        and (i->>'company_id') is not null and (i->>'company_id')::uuid = any(f);   -- только фирмы с согласием
      res := res || jsonb_build_object('due', v);
      select coalesce(jsonb_agg(jsonb_build_object('title', u.title, 'due', u.due_date) order by u.due_date), '[]'::jsonb) into v
      from public.user_tasks u where u.assignee_id = t.owner_id and u.status <> 'done' and u.due_date is not null and u.due_date <= d
        and not exists (select 1 from public.user_task_firms tf where tf.task_id = u.id and not (tf.company_id = any(f)));   -- задачи по фирмам без согласия — нет
      res := res || jsonb_build_object('tasks', v);
    end if;
  else
    -- что сегодня проверили роботы
    select coalesce(jsonb_agg(x order by x->>'name'), '[]'::jsonb) into v from (
      select jsonb_build_object('name', r.name, 'firms', count(distinct e.company_id), 'attn', count(distinct e.company_id) filter (where e.severity::text <> 'info')) x
      from public.events e
      join public.robots r on r.id = e.robot_id
      join public.memberships m on m.company_id = e.company_id and m.user_id = t.owner_id
      where e.company_id = any(f) and e.created_at >= d0
        and (m.role::text = 'owner' or m.robot_ids is null or e.robot_id = any(m.robot_ids))
      group by r.id, r.name) q;
    res := res || jsonb_build_object('robots', v);
    select to_jsonb(count(*)) into v from public.robot_runs rr where rr.created_at >= d0 and rr.status = 'error' and rr.company_ids && f;
    res := res || jsonb_build_object('run_errors', v);
    -- кто что сделал
    select coalesce(jsonb_agg(x order by ((x->>'marks')::int + (x->>'done')::int + (x->>'runs')::int) desc), '[]'::jsonb) into v from (
      select jsonb_build_object('name', coalesce(nullif(btrim(p.full_name), ''), 'Без имени'),
        'marks', count(*) filter (where a.kind = 'mark'), 'done', count(*) filter (where a.kind = 'done'),
        'runs', count(*) filter (where a.kind = 'run'), 'seen', count(*) filter (where a.kind = 'seen')) x
      from public.activity_log a join public.profiles p on p.id = a.actor
      where a.at >= d0 and a.company_id = any(f) and a.kind in ('mark', 'done', 'run', 'seen')
      group by p.id, p.full_name) q;
    res := res || jsonb_build_object('people', v);
    if mine then
      select coalesce(jsonb_agg(jsonb_build_object('title', u.title) order by u.done_at), '[]'::jsonb) into v
      from public.user_tasks u where u.status = 'done' and u.done_at >= d0 and (u.assignee_id = t.owner_id or u.created_by = t.owner_id)
        and not exists (select 1 from public.user_task_firms tf where tf.task_id = u.id and not (tf.company_id = any(f)));
      res := res || jsonb_build_object('tasks_done', v);
    end if;
  end if;
  return res;
end $$;
revoke all on function public.notify_digest_data(uuid, text) from public, anon, authenticated;
grant execute on function public.notify_digest_data(uuid, text) to service_role;

-- проверка:
--   select k, v from private.settings where k in ('tg_clients', 'tg_admin');
--   select short_no, notify_label from public.companies order by short_no limit 5;
--   update public.companies set notify_label = 'Иванов' where id = '<id>';   -- ошибка «похоже на фамилию»
--   select public.tg_consent_status();   -- под пользователем
--   select count(*) from public.notify_targets t where cardinality(private.notify_target_firms(t)) > 0;   -- 0, пока согласий нет
