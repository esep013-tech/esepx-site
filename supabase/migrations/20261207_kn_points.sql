-- «Мониторинг КН»: что прочитано сегодня — по каждому пункту (карточка docs/tasks/2026-12-07-kn-punkty-proverki.md).
-- Идемпотентно. Порядок: esep-test → проверка → (после «в бой») тем же файлом в main.
--
-- 1) public.kn_points — последнее состояние каждого пункта работы робота у фирмы (ls_request, ls, kn, kgd, notices, profile, reports).
--    Пишет только robot-api (service role) через private.kn_point; участники фирмы читают.
-- 2) public.kn_points_today(company) — пункты на сегодня для страницы робота: только чтение, kn_cycle не трогает
--    (kn_plan_cycle для показа не вызываем — он вставляет строки в kn_cycle).
-- public.kn_step не меняется (тела нет в репозитории).

-- ===== 1 =====
create table if not exists public.kn_points (
  company_id uuid not null references public.companies(id) on delete cascade,
  step text not null,
  status text not null check (status in ('done', 'wait', 'error')),
  note text,
  at timestamptz not null default now(),
  primary key (company_id, step)
);
alter table public.kn_points enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'kn_points' and policyname = 'kn_points_select') then
    create policy kn_points_select on public.kn_points for select to authenticated using (private.is_member(company_id) or private.is_admin());
  end if;
end $$;
-- писать из браузера нельзя: только чтение участникам фирмы
revoke insert, update, delete, truncate, references, trigger on table public.kn_points from anon, authenticated;
revoke select on table public.kn_points from anon;
grant select on table public.kn_points to authenticated;
grant all on table public.kn_points to service_role;

create or replace function private.kn_point(p_company uuid, p_step text, p_status text, p_note text default null)
 returns void language sql security definer set search_path to '' as $$
  insert into public.kn_points(company_id, step, status, note, at)
  values (p_company, p_step, p_status, left(nullif(p_note, ''), 400), now())
  on conflict (company_id, step) do update set status = excluded.status, note = excluded.note, at = excluded.at;
$$;
revoke all on function private.kn_point(uuid, text, text, text) from public, anon, authenticated;
grant execute on function private.kn_point(uuid, text, text, text) to service_role;

-- robot-api зовёт через PostgREST (схема public): обёртка только для service role
create or replace function public.kn_point(p_company uuid, p_step text, p_status text, p_note text default null)
 returns void language sql security definer set search_path to '' as $$
  select private.kn_point(p_company, p_step, p_status, p_note);
$$;
revoke all on function public.kn_point(uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.kn_point(uuid, text, text, text) to service_role;

-- ===== 2 =====
-- {date, late, points:[{key, state:'ok'|'err'|'wait'|'off', at, note, req_at, last_at}]} — ключи ls, kgd, notices, profile, reports.
-- ВНИМАНИЕ: «что в плане сегодня» повторяет private.kn_plan_cycle (день цикла kn_cycle_day, строка kn_cycle, отбор отчётов
-- из firm_tax_rows2). Меняешь план там — поправь и здесь.
create or replace function public.kn_points_today(p_company uuid)
 returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare loc timestamp := now() at time zone 'Asia/Almaty';
  today date := loc::date;
  cd date := private.kn_cycle_day(p_company, today);
  c public.kn_cycle; s public.kn_cycle;
  pt jsonb;           -- kn_points фирмы: {step: {status, note, at}}
  rep boolean; in_kn boolean; in_ls boolean; in_rep boolean;
  rs_ls timestamptz; card_at timestamptz;
  pts jsonb := '[]'::jsonb; k text; p jsonb; r jsonb;
  dd constant text := 'Asia/Almaty';
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  if cd is not null then select * into c from public.kn_cycle where company_id = p_company and week = cd; end if;
  select * into s from public.kn_cycle where company_id = p_company and week = today and ls_only;   -- день «только Мои документы»
  select coalesce(jsonb_object_agg(x.step, jsonb_build_object('status', x.status, 'note', x.note, 'at', x.at, 'today', (x.at at time zone dd)::date = today)), '{}'::jsonb)
    into pt from public.kn_points x where x.company_id = p_company;
  select max(m.at) into rs_ls from public.robot_status m join public.robots rb on rb.id = m.robot_id and rb.code = 'kn_monitoring'
   where m.company_id = p_company and m.key = 'ls_request';
  select co.kgd_card_at into card_at from public.companies co where co.id = p_company;
  -- тот же отбор отчётов, что в kn_plan_cycle
  rep := exists (select 1 from private.firm_tax_rows2(p_company) t
                  where t.state in ('open','maybe','overdue') or (t.state = 'none' and today <= t.due + 7));
  -- проверка КН в цикле не закрыта или закрыта сегодня
  in_kn := cd is not null and (c.company_id is null or c.kn_done_at is null or (c.kn_done_at at time zone dd)::date = today);
  -- ЛС: только в настоящей строке цикла (в строке «только Мои документы» ls_done_at ставится сразу, без чтения)
  in_ls := cd is not null and not coalesce(c.ls_only, false)
           and (c.company_id is null or c.ls_done_at is null or (c.ls_done_at at time zone dd)::date = today);
  in_rep := rep or (c.reports_done_at at time zone dd)::date = today or (s.reports_done_at at time zone dd)::date = today;

  foreach k in array array['ls', 'kgd', 'notices', 'profile', 'reports'] loop
    r := null;
    -- 1. своя запись пункта сегодня
    p := pt -> k;
    if p is not null and (p ->> 'today')::boolean then
      r := jsonb_build_object('state', case p ->> 'status' when 'done' then 'ok' when 'error' then 'err' else 'wait' end,
                              'at', p -> 'at', 'note', p -> 'note');
    end if;
    -- 2. то, что приходит от прежнего процесса
    if r is null and k in ('kgd', 'notices') then
      p := pt -> 'kn';
      if p is not null and (p ->> 'today')::boolean then
        r := jsonb_build_object('state', case p ->> 'status' when 'done' then 'ok' when 'error' then 'err' else 'wait' end,
                                'at', p -> 'at', 'note', p -> 'note');
      elsif (c.kn_done_at at time zone dd)::date = today then
        r := jsonb_build_object('state', 'ok', 'at', c.kn_done_at);
      end if;
    elsif r is null and k = 'ls' then
      if not coalesce(c.ls_only, false) and (c.ls_done_at at time zone dd)::date = today then
        r := jsonb_build_object('state', 'ok', 'at', c.ls_done_at);
      elsif in_ls then
        p := pt -> 'ls_request';
        if p is not null and (p ->> 'today')::boolean and p ->> 'status' = 'error' then
          r := jsonb_build_object('state', 'err', 'at', p -> 'at', 'note', coalesce(p ->> 'note', 'запрос ЛС не отправлен'));
        end if;
      end if;
    elsif r is null and k = 'profile' then
      if (card_at at time zone dd)::date = today then r := jsonb_build_object('state', 'ok', 'at', card_at); end if;
    elsif r is null and k = 'reports' then
      if (c.reports_done_at at time zone dd)::date = today then r := jsonb_build_object('state', 'ok', 'at', c.reports_done_at);
      elsif (s.reports_done_at at time zone dd)::date = today then r := jsonb_build_object('state', 'ok', 'at', s.reports_done_at);
      end if;
    end if;
    -- 3. в плане и не прочитано — ждём; не в плане — когда читался в последний раз
    if r is null and ((k = 'ls' and in_ls) or (k in ('kgd', 'notices', 'profile') and in_kn) or (k = 'reports' and in_rep)) then
      r := jsonb_build_object('state', 'wait');
    end if;
    if r is null then
      r := jsonb_build_object('state', 'off', 'last_at', case k
        when 'ls' then greatest(
          (select max(x.ls_done_at) from public.kn_cycle x where x.company_id = p_company and not x.ls_only),
          case when pt -> 'ls' ->> 'status' = 'done' then (pt -> 'ls' ->> 'at')::timestamptz end)
        when 'profile' then greatest(card_at, case when pt -> 'profile' ->> 'status' = 'done' then (pt -> 'profile' ->> 'at')::timestamptz end)
        when 'reports' then greatest(
          (select max(x.reports_done_at) from public.kn_cycle x where x.company_id = p_company),
          case when pt -> 'reports' ->> 'status' = 'done' then (pt -> 'reports' ->> 'at')::timestamptz end)
        else greatest(
          (select max(x.kn_done_at) from public.kn_cycle x where x.company_id = p_company and not x.ls_only),
          case when pt -> k ->> 'status' = 'done' then (pt -> k ->> 'at')::timestamptz end,
          case when pt -> 'kn' ->> 'status' = 'done' then (pt -> 'kn' ->> 'at')::timestamptz end)
        end);
    end if;
    -- ЛС: когда запрошен (для «запрошен 00:10, ждём»)
    if k = 'ls' and r ->> 'state' = 'wait' and in_ls then
      r := r || jsonb_build_object('req_at', greatest(c.ls_requested_at,
             case when pt -> 'ls_request' ->> 'status' = 'done' then (pt -> 'ls_request' ->> 'at')::timestamptz end,
             case when (rs_ls at time zone dd)::date = today then rs_ls end));
    end if;
    pts := pts || jsonb_build_array(jsonb_build_object('key', k) || jsonb_strip_nulls(r));
  end loop;
  return jsonb_build_object('date', today, 'late', loc::time >= time '23:30', 'points', pts);
end $function$;
revoke all on function public.kn_points_today(uuid) from public, anon;
grant execute on function public.kn_points_today(uuid) to authenticated, service_role;

comment on function private.kn_plan_cycle(uuid, boolean) is
  'План дня «Мониторинга КН». Логика «что в плане сегодня» повторена в public.kn_points_today (только чтение) — меняешь здесь, поправь и там.';
