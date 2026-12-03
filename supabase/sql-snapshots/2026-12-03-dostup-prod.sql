-- Снимок с боевого esep-cabinet на 03.12.2026 (только для чтения).
-- Роли (enum public.member_role): owner, manager, chief_accountant, operator_1c, service
-- Политики: user_features — user_features_admin ALL using(private.is_admin()) check(private.is_admin()); у ai_access и ai_usage политик НЕТ.
-- Столбцы: ai_access(user_id uuid, daily_limit integer, added_at timestamptz); ai_usage(user_id uuid, day date, n integer); user_features(user_id uuid, feature text, granted_at timestamptz)
-- Пользователи боя (без контактов): Диана — feat=inv, ai=нет, can_run_uipath=false, роли operator_1c;
--   Ирина — feat=-, ai=нет, uipath=false, owner; Азиза — feat=inv, ai=20, uipath=true, operator_1c; Жанна (админ ESEP) — feat=-, ai=без лимита (null), uipath=false, owner+service.

CREATE OR REPLACE FUNCTION public.ai_status() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $function$
  select coalesce((select jsonb_build_object('access', true, 'limit', a.daily_limit,
      'used', coalesce((select u.n from public.ai_usage u where u.user_id = a.user_id and u.day = (now() at time zone 'Asia/Qyzylorda')::date), 0))
    from public.ai_access a where a.user_id = (select auth.uid())), jsonb_build_object('access', false));
$function$;

CREATE OR REPLACE FUNCTION public.ai_take(p_user uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
declare a record; d date := (now() at time zone 'Asia/Qyzylorda')::date; k int;
begin
  select * into a from public.ai_access where user_id = p_user;
  if a.user_id is null then return jsonb_build_object('ok', false, 'error', 'Помощник для вашей учётной записи не включён.'); end if;
  select n into k from public.ai_usage where user_id = p_user and day = d;
  k := coalesce(k, 0);
  if a.daily_limit is not null and k >= a.daily_limit then
    return jsonb_build_object('ok', false, 'used', k, 'limit', a.daily_limit, 'error', 'На сегодня обращения к помощнику закончились (' || k || ' из ' || a.daily_limit || '). Счётчик обнулится завтра.');
  end if;
  insert into public.ai_usage(user_id, day, n) values (p_user, d, 1) on conflict (user_id, day) do update set n = public.ai_usage.n + 1 returning n into k;
  return jsonb_build_object('ok', true, 'used', k, 'limit', a.daily_limit);
end $function$;

CREATE OR REPLACE FUNCTION public.am_i_admin() RETURNS boolean LANGUAGE sql STABLE SET search_path TO '' AS $function$ select private.is_admin(); $function$;

-- ВНИМАНИЕ: сопровождение (service) сейчас МОЖЕТ писать в 1С. Решение Жанны 03.12: сопровождение только смотрит → убрать 'service'.
CREATE OR REPLACE FUNCTION public.bank_can_write(p_company uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $function$
  select private.has_role(p_company, array['owner','chief_accountant','service','operator_1c']::public.member_role[]) or private.is_admin() $function$;

CREATE OR REPLACE FUNCTION public.has_feature(p_feature text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $function$
  select private.is_admin() or exists (select 1 from public.user_features where user_id = auth.uid() and feature = p_feature) $function$;

CREATE OR REPLACE FUNCTION private.is_admin() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $function$
  select exists (select 1 from public.platform_admins where user_id = auth.uid()); $function$;

CREATE OR REPLACE FUNCTION public.my_features() RETURNS text[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $function$
  select coalesce(array_agg(feature), '{}') from public.user_features where user_id = auth.uid() $function$;
