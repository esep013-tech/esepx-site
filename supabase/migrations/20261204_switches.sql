-- 04.12.2026 — «Управление → Роботы и функции»: выключатели администратора ESEP без правки кода (решение Жанны 04.12.2026).
-- Одинаково в esep-test и esep-cabinet. Данные клиентов не меняются; идемпотентно.
--
-- Роботы. robots.is_active = «робот есть в каталоге»: при false робот пропадает из каталога, а подключённые к фирмам
-- перестают быть видны — для временного выключения это не подходит. Поэтому отдельная пауза: robots.paused_at.
-- На паузе: private.robot_on = false (робот не работает ни у одной фирмы), новые запуски и заявки не создаются
-- (пользователь получает «Робот временно недоступен», плановые — закрываются сразу с пометкой), robot-api и robot-1c
-- не отдают и не берут задания. company_robots (подключения, настройки, пробный, «Оплачено до») не трогаются —
-- сняли паузу, и всё работает как было.
--
-- Функции кабинета: public.app_features (code → off). Выключенная функция скрыта в кабинете, а функции сервера
-- (bank-1c, bank-write, inv-1c, akt-1c) отвечают «Функция временно недоступна».
-- Журнал: public.app_switch_log (кто, когда, что, вкл/выкл) — читает только администратор ESEP.

-- 1. Пауза робота
alter table public.robots add column if not exists paused_at timestamptz;
alter table public.robots add column if not exists paused_by uuid references auth.users(id) on delete set null;

-- 2. Функции кабинета
create table if not exists public.app_features (
  code text primary key,
  title text not null,
  sort int not null default 0,
  off boolean not null default false,
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz
);
alter table public.app_features enable row level security;
drop policy if exists app_features_read on public.app_features;
create policy app_features_read on public.app_features for select to authenticated using (true);
revoke all on public.app_features from anon, authenticated;
grant select on public.app_features to authenticated;
grant all on public.app_features to service_role;

insert into public.app_features (code, title, sort) values
  ('bank_upload', 'Загрузить выписку — разноска выписок банка в 1С', 10),
  ('inv_upload', 'Загрузить счёт — счета от поставщиков в 1С', 20),
  ('akt_upload', 'Загрузить акт сверки — сверка актов с 1С', 30),
  ('ai_file', 'Загрузка файла через 📎 у помощника', 40)
on conflict (code) do update set title = excluded.title, sort = excluded.sort;

-- 3. Журнал переключений
create table if not exists public.app_switch_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  by uuid references auth.users(id) on delete set null,
  kind text not null check (kind in ('robot', 'feature')),
  code text not null,
  title text,
  off boolean not null
);
alter table public.app_switch_log enable row level security;
revoke all on public.app_switch_log from anon, authenticated;
grant all on public.app_switch_log to service_role;

-- 4. Проверки для SQL и функций сервера
create or replace function private.feature_off(p_code text)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select coalesce((select f.off from public.app_features f where f.code = p_code), false);
$function$;
revoke all on function private.feature_off(text) from public, anon, authenticated;

create or replace function public.feature_off(p_code text)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select private.feature_off(p_code);
$function$;
revoke all on function public.feature_off(text) from public, anon, authenticated;
grant execute on function public.feature_off(text) to authenticated, service_role;

-- то же правило «робот работает у фирмы», плюс пауза робота для всех
create or replace function private.robot_on(p_company uuid, p_robot uuid)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select exists (select 1 from public.company_robots cr
                 join public.robots r on r.id = cr.robot_id and r.paused_at is null
                  where cr.company_id = p_company and cr.robot_id = p_robot and cr.enabled and cr.status = 'active'
                    and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now()));
$function$;
grant execute on function private.robot_on(uuid, uuid) to authenticated, service_role;

-- 5. Новые запуски приостановленного робота: от пользователя — ошибка с понятным текстом, плановые (cron) — закрываются сразу
create or replace function private.robot_paused_guard()
 returns trigger language plpgsql security definer set search_path = '' as $function$
declare v_paused boolean;
begin
  if tg_table_name = 'uipath_queue' then
    select r.paused_at is not null into v_paused from public.robots r where r.code = new.robot_code;
  else
    select r.paused_at is not null into v_paused from public.robots r where r.id = new.robot_id;
  end if;
  if not coalesce(v_paused, false) then return new; end if;
  if (select auth.uid()) is not null then
    raise exception 'Робот временно недоступен';
  end if;
  if tg_table_name = 'uipath_queue' then
    new.status := 'cancelled';
  else
    new.status := 'error';
  end if;
  new.finished_at := now();
  new.note := 'Робот временно недоступен (пауза администратора ESEP)';
  return new;
end $function$;
revoke all on function private.robot_paused_guard() from public, anon, authenticated;

drop trigger if exists robot_runs_paused_guard on public.robot_runs;
create trigger robot_runs_paused_guard before insert on public.robot_runs
  for each row execute function private.robot_paused_guard();
drop trigger if exists uipath_queue_paused_guard on public.uipath_queue;
create trigger uipath_queue_paused_guard before insert on public.uipath_queue
  for each row execute function private.robot_paused_guard();

-- 6. Переключение — только администратор ESEP; каждое действие — в журнал
create or replace function public.admin_switch_set(p_kind text, p_code text, p_off boolean)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := (select auth.uid()); v_title text; v_was boolean;
begin
  if me is null or not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_kind = 'robot' then
    select r.name, r.paused_at is not null into v_title, v_was from public.robots r where r.code = p_code;
    if v_title is null then raise exception 'Робот не найден'; end if;
    if v_was is distinct from p_off then
      update public.robots set paused_at = case when p_off then now() end, paused_by = case when p_off then me end where code = p_code;
    end if;
  elsif p_kind = 'feature' then
    select f.title, f.off into v_title, v_was from public.app_features f where f.code = p_code;
    if v_title is null then raise exception 'Функция не найдена'; end if;
    if v_was is distinct from p_off then
      update public.app_features set off = p_off, updated_by = me, updated_at = now() where code = p_code;
    end if;
  else
    raise exception 'Неизвестный вид: %', p_kind;
  end if;
  if v_was is distinct from p_off then
    insert into public.app_switch_log (by, kind, code, title, off) values (me, p_kind, p_code, v_title, p_off);
  end if;
  return jsonb_build_object('ok', true, 'changed', v_was is distinct from p_off);
end $function$;
revoke all on function public.admin_switch_set(text, text, boolean) from public, anon;
grant execute on function public.admin_switch_set(text, text, boolean) to authenticated;

create or replace function public.admin_switch_log(p_limit int default 200)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'kind', l.kind, 'code', l.code, 'title', l.title, 'off', l.off,
      'who', coalesce(nullif(btrim(p.full_name), ''), 'Без имени')) order by l.at desc)
    from (select * from public.app_switch_log order by at desc limit greatest(1, least(coalesce(p_limit, 200), 1000))) l
    left join public.profiles p on p.id = l.by), '[]'::jsonb);
end $function$;
revoke all on function public.admin_switch_log(int) from public, anon;
grant execute on function public.admin_switch_log(int) to authenticated;
