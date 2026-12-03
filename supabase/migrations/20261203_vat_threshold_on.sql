-- 03.12.2026 — порог считается только там, где контролёр подключён (решение Жанны): подарком или куплен.
-- «Подключён» — правило private.robot_on: enabled, status = 'active', пробный не истёк.
--   «Контроль порога НДС» (vat_threshold) — фирмы на ОУР без НДС; «Контроль порога СНР» (snr_threshold) — фирмы на упрощённой декларации.
-- Применять после 20261203_a_vat_snr.sql, 20261203_snr_oked.sql, 20261203_snr_threshold.sql и 20261203_trial_stage1.sql (там private.robot_on) — по алфавиту так и идёт.
-- private.vat_check_kick и cron не меняются: kick(null) запускает robot-1c, а он сам берёт только фирмы с подключённым контролёром.
-- Идемпотентно; адресов проектов в файле нет.

-- 1. Подключён ли контролёр порога у фирмы: по режиму фирмы — свой контролёр
create or replace function private.threshold_on(p_company uuid, p_code text) returns boolean language sql stable security definer set search_path to '' as $function$
  select exists (select 1 from public.robots r where r.code = p_code and private.robot_on(p_company, r.id));
$function$;
revoke all on function private.threshold_on(uuid, text) from public, anon, authenticated;
grant execute on function private.threshold_on(uuid, text) to service_role;

-- 2. «↻ Обновить» по своим фирмам — только где подключён подходящий контролёр
create or replace function public.vat_check_mine() returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); f record; n int := 0;
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  for f in select c.id from public.companies c join public.memberships m on m.company_id = c.id and m.user_id = me
           where c.archived_at is null and c.onec_url is not null
             and ((c.tax_regime = 'general' and c.vat_payer = false and private.threshold_on(c.id, 'vat_threshold'))
               or (c.tax_regime = 'simplified' and private.threshold_on(c.id, 'snr_threshold')))
           limit 100 loop
    perform private.vat_check_kick(f.id); n := n + 1;
  end loop;
  return jsonb_build_object('firms', n);
end $function$;

-- 3. «↻ Обновить» по одной фирме — только при подключённом контролёре
create or replace function public.vat_check_now(p_company uuid) returns void language plpgsql security definer set search_path to '' as $function$
declare c record;
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  select tax_regime, vat_payer into c from public.companies where id = p_company;
  if not ((c.tax_regime = 'general' and c.vat_payer = false and private.threshold_on(p_company, 'vat_threshold'))
          or (c.tax_regime = 'simplified' and private.threshold_on(p_company, 'snr_threshold'))) then
    raise exception 'Контролёр порога у фирмы не подключён';
  end if;
  perform private.vat_check_kick(p_company);
end $function$;

-- 4. Какие мои фирмы под контролем порога (для «Главной» и чек-листа «Закрытие года»)
create or replace function public.threshold_on_mine() returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  return jsonb_build_object(
    'vat', coalesce((select jsonb_agg(c.id) from public.companies c join public.memberships m on m.company_id = c.id and m.user_id = me
                      where c.archived_at is null and c.tax_regime = 'general' and c.vat_payer = false and private.threshold_on(c.id, 'vat_threshold')), '[]'::jsonb),
    'snr', coalesce((select jsonb_agg(c.id) from public.companies c join public.memberships m on m.company_id = c.id and m.user_id = me
                      where c.archived_at is null and c.tax_regime = 'simplified' and private.threshold_on(c.id, 'snr_threshold')), '[]'::jsonb));
end $function$;
revoke all on function public.threshold_on_mine() from public, anon;
grant execute on function public.threshold_on_mine() to authenticated, service_role;

-- одна фирма: подключён ли её контролёр (плашка в фирме)
create or replace function public.firm_threshold_on(p_company uuid) returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  return jsonb_build_object('vat', private.threshold_on(p_company, 'vat_threshold'), 'snr', private.threshold_on(p_company, 'snr_threshold'));
end $function$;
revoke all on function public.firm_threshold_on(uuid) from public, anon;
grant execute on function public.firm_threshold_on(uuid) to authenticated, service_role;

-- 5. ОКЭД для СНР — только у фирм с подключённым «Контролем порога СНР»
create or replace function public.snr_oked_mine() returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('company_id', c.id, 'name', c.name) || private.snr_oked_check(c.id) order by c.name)
    from public.companies c
   where c.archived_at is null and c.tax_regime = 'simplified'
     and exists (select 1 from public.memberships m where m.company_id = c.id and m.user_id = me)
     and private.threshold_on(c.id, 'snr_threshold')), '[]'::jsonb);
end $function$;

create or replace function public.firm_snr_oked(p_company uuid) returns jsonb language plpgsql stable security definer set search_path to '' as $function$
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  if not private.threshold_on(p_company, 'snr_threshold') then return jsonb_build_object('state', 'off'); end if;
  return private.snr_oked_check(p_company);
end $function$;
