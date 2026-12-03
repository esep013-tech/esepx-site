-- Доступ по ролям (карточка docs/tasks/2026-12-03-dostup-po-rolyam.md, решение Жанны 03.12.2026):
-- по именам ничего не делим — что видит и что может пользователь, решает его роль в фирме.
-- Идемпотентно. Порядок: esep-test → проверка → (после «в бой») esep-cabinet.
--
-- ЧАСТЬ 1 — новые функции (существующие не меняются):
--   role_rights()            — матрица «действие → роли», один источник правды (её же читает кабинет);
--   role_can(role, action)   — может ли роль;
--   firm_can(company, action)— может ли вошедший в этой фирме (по его роли);
--   my_can_any(action)       — администратор ESEP или хоть одна фирма, где роль может (вход в inv-1c).
-- ЧАСТЬ 2 — защита таблиц user_features и ai_access.
-- ЧАСТЬ 3 — помощник всем с общим дневным лимитом: ai_status / ai_take — ЖДЁТ текущих текстов функций из базы
--   (переписывать вслепую нельзя), будет дописана сюда же.
-- bank_can_write не меняется: запись в 1С — владелец, главный бухгалтер, оператор 1С (ответ Жанны 1: сопровождение не пишет).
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
  select coalesce(public.am_i_admin(), false) or exists (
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
alter table public.user_features enable row level security;
alter table public.ai_access enable row level security;
revoke all on public.user_features from anon;
revoke all on public.ai_access from anon;
-- Проверка после применения (должно быть: rowsecurity = true; политики — только для администратора):
--   select relname, relrowsecurity from pg_class where relname in ('user_features', 'ai_access');
--   select tablename, policyname, cmd, roles, qual, with_check from pg_policies where tablename in ('user_features', 'ai_access');

-- ===== ЧАСТЬ 3: помощник всем (ЖДЁТ текстов ai_status, ai_take, ai_access, ai_usage) =====
