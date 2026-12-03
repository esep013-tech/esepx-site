-- Доступ по ролям (карточка docs/tasks/2026-12-03-dostup-po-rolyam.md, решение Жанны 03.12.2026):
-- по именам ничего не делим — что видит и что может пользователь, решает его роль в фирме.
-- Идемпотентно. Порядок: esep-test → проверка → (после «в бой») esep-cabinet.
--
-- ЧАСТЬ 1 — новые функции (существующие не меняются):
--   role_rights()            — матрица «действие → роли», один источник правды (её же читает кабинет);
--   role_can(role, action)   — может ли роль;
--   firm_can(company, action)— может ли вошедший в этой фирме (по его роли);
--   my_can_any(action)       — администратор ESEP или хоть одна фирма, где роль может (вход в inv-1c).
-- ЧАСТЬ 2 — защита таблиц user_features, ai_access, ai_usage.
-- ЧАСТЬ 3 — помощник всем с общим дневным лимитом (ai_status, ai_take; тексты сняты с боя — supabase/sql-snapshots/2026-12-03-dostup-prod.sql).
-- ЧАСТЬ 4 — bank_can_write: сопровождение больше не записывает в 1С (ответ Жанны 1); администратор ESEP — как раньше.
-- has_feature / my_features не меняются и больше не вызываются новым кабинетом и inv-1c (старые вкладки не ломаются);
-- user_features удаляется отдельным SQL после проверки в бою.

-- ===== ЧАСТЬ 1 =====
create or replace function public.role_rights()
returns jsonb
language sql
immutable
set search_path = public
as $$
  select jsonb_build_object(
    'bank_view',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'bank_write', jsonb_build_array('owner', 'chief_accountant', 'operator_1c'),
    'inv_view',   jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'inv_write',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c'),
    'akt_view',   jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'akt_write',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c'),
    'robot_run',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'robot_pick', jsonb_build_array('owner', 'chief_accountant', 'service'),
    'req_edit',   jsonb_build_array('owner', 'chief_accountant', 'service'),
    'mark',       jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'note',       jsonb_build_array('owner', 'manager', 'chief_accountant', 'operator_1c', 'service'),
    'ai',         jsonb_build_array('owner', 'manager', 'chief_accountant', 'operator_1c', 'service')
  );
$$;

create or replace function public.role_can(p_role text, p_action text)
returns boolean
language sql
immutable
set search_path = public
as $$
  select coalesce(public.role_rights() -> p_action ? p_role, false);
$$;

create or replace function public.firm_can(p_company uuid, p_action text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.memberships m
    where m.company_id = p_company and m.user_id = auth.uid() and public.role_can(m.role::text, p_action)
  );
$$;

create or replace function public.my_can_any(p_action text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select private.is_admin() or exists (
    select 1 from public.memberships m
    where m.user_id = auth.uid() and public.role_can(m.role::text, p_action)
  );
$$;

revoke all on function public.role_rights() from public, anon;
revoke all on function public.role_can(text, text) from public, anon;
revoke all on function public.firm_can(uuid, text) from public, anon;
revoke all on function public.my_can_any(text) from public, anon;
grant execute on function public.role_rights() to authenticated, service_role;
grant execute on function public.role_can(text, text) to authenticated, service_role;
grant execute on function public.firm_can(uuid, text) to authenticated, service_role;
grant execute on function public.my_can_any(text) to authenticated, service_role;

-- ===== ЧАСТЬ 2: user_features и ai_access =====
-- Кабинет и функции читают их только через функции (security definer) и служебным ключом — прямой доступ anon не нужен.
-- В выгрузке прав из боя у anon полный доступ к user_features — защищала только RLS. Закрываем.
-- user_features: политика user_features_admin (только администратор) есть; закрываем anon.
-- ai_access, ai_usage: политик нет — доступ только через функции security definer (ai_status, ai_take) и служебным ключом.
alter table public.user_features enable row level security;
alter table public.ai_access enable row level security;
alter table public.ai_usage enable row level security;
revoke all on public.user_features from anon;
revoke all on public.ai_access from anon, authenticated;
revoke all on public.ai_usage from anon, authenticated;
-- Проверка после применения (rowsecurity = true у всех трёх):
--   select relname, relrowsecurity from pg_class where relname in ('user_features', 'ai_access', 'ai_usage');
--   select tablename, policyname, cmd, roles, qual, with_check from pg_policies where tablename in ('user_features', 'ai_access', 'ai_usage');

-- ===== ЧАСТЬ 3: помощник всем =====
-- Доступ — у каждого, кто состоит хоть в одной фирме, и у администратора ESEP. Общий дневной лимит — private.settings, ключ ai_daily_limit (по умолчанию 20).
-- Строка ai_access — исключение: свой лимит (daily_limit; null — без лимита, 0 — помощник выключен этому человеку).
-- Нечисловое ai_daily_limit — считается 20.
insert into private.settings (k, v) select 'ai_daily_limit', '20' where not exists (select 1 from private.settings where k = 'ai_daily_limit');

create or replace function private.ai_limit_of(p_user uuid)
returns jsonb
language sql
stable
security definer
set search_path to ''
as $$
  -- {"access": bool, "limit": int|null}
  select case
    when exists (select 1 from public.ai_access a where a.user_id = p_user and a.daily_limit = 0)
      then jsonb_build_object('access', false, 'limit', 0)   -- исключение «выключен»: кнопки помощника нет
    when exists (select 1 from public.ai_access a where a.user_id = p_user)
      then jsonb_build_object('access', true, 'limit', (select a.daily_limit from public.ai_access a where a.user_id = p_user))
    when exists (select 1 from public.memberships m where m.user_id = p_user)
      or exists (select 1 from public.platform_admins pa where pa.user_id = p_user)
      then jsonb_build_object('access', true, 'limit', coalesce((select case when trim(s.v) ~ '^[0-9]{1,6}$' then trim(s.v)::int end from private.settings s where s.k = 'ai_daily_limit'), 20))
    else jsonb_build_object('access', false, 'limit', null)
  end;
$$;
revoke all on function private.ai_limit_of(uuid) from public, anon, authenticated;

create or replace function public.ai_status()
returns jsonb
language sql
stable
security definer
set search_path to ''
as $$
  select case when (l ->> 'access')::boolean
    then jsonb_build_object('access', true, 'limit', l -> 'limit',
      'used', coalesce((select u.n from public.ai_usage u where u.user_id = (select auth.uid()) and u.day = (now() at time zone 'Asia/Qyzylorda')::date), 0))
    else jsonb_build_object('access', false) end
  from (select private.ai_limit_of((select auth.uid())) as l) x;
$$;

create or replace function public.ai_take(p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare l jsonb; lim int; d date := (now() at time zone 'Asia/Qyzylorda')::date; k int;
begin
  l := private.ai_limit_of(p_user);
  if not (l ->> 'access')::boolean then return jsonb_build_object('ok', false, 'error', 'Помощник доступен пользователям, которые состоят в фирме кабинета.'); end if;
  lim := (l ->> 'limit')::int;
  select n into k from public.ai_usage where user_id = p_user and day = d;
  k := coalesce(k, 0);
  if lim is not null and k >= lim then
    return jsonb_build_object('ok', false, 'used', k, 'limit', lim, 'error', 'На сегодня вопросы к помощнику закончились (' || k || ' из ' || lim || '). Счётчик обнулится завтра.');
  end if;
  insert into public.ai_usage(user_id, day, n) values (p_user, d, 1) on conflict (user_id, day) do update set n = public.ai_usage.n + 1 returning n into k;
  return jsonb_build_object('ok', true, 'used', k, 'limit', lim);
end $$;

-- права — как в бою: ai_status вызывает вошедший, ai_take — только функция assistant служебным ключом
revoke all on function public.ai_status() from public, anon;
grant execute on function public.ai_status() to authenticated, service_role;
revoke all on function public.ai_take(uuid) from public, anon, authenticated;
grant execute on function public.ai_take(uuid) to service_role;

-- ===== ЧАСТЬ 4: запись в 1С — владелец, главный бухгалтер, оператор 1С (без сопровождения) =====
-- В бою сопровождение есть только у Жанны — она администратор ESEP и пишет как администратор, доступ не теряет.
create or replace function public.bank_can_write(p_company uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select private.has_role(p_company, array['owner','chief_accountant','operator_1c']::public.member_role[]) or private.is_admin()
$$;
