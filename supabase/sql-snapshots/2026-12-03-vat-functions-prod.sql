-- НЕ ВЫПОЛНЯТЬ: снимок боевой базы, URL боевой
-- Снимок функций порога НДС с боевого esep-cabinet на 03.12.2026 (только для чтения; URL в vat_check_kick — боевой, в тесте свой).
CREATE OR REPLACE FUNCTION private.guard_vat_turnover() RETURNS trigger LANGUAGE plpgsql SET search_path TO '' AS $function$
begin
  if coalesce(auth.role(),'') <> 'service_role' and current_user not in ('postgres','service_role','supabase_admin') then
    new.vat_turnover := old.vat_turnover; new.vat_turnover_at := old.vat_turnover_at; new.vat_turnover_err := old.vat_turnover_err; new.vat_turnover_year := old.vat_turnover_year;
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION private.vat_check_kick(p_company uuid DEFAULT NULL::uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
declare v_key text;
begin
  select v into v_key from private.settings where k = 'server_robot_key';
  perform net.http_post(url := 'https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1/robot-1c',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('vat_check', true, 'company_id', p_company), timeout_milliseconds := 5000);
end $function$;

CREATE OR REPLACE FUNCTION public.vat_check_mine() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
declare me uuid := (select auth.uid()); f record; n int := 0;
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  for f in select c.id from public.companies c join public.memberships m on m.company_id = c.id and m.user_id = me
           where c.archived_at is null and c.tax_regime = 'general' and c.vat_payer = false and c.onec_url is not null limit 100 loop
    perform private.vat_check_kick(f.id); n := n + 1;
  end loop;
  return jsonb_build_object('firms', n);
end $function$;

CREATE OR REPLACE FUNCTION public.vat_check_now(p_company uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  perform private.vat_check_kick(p_company);
end $function$;

CREATE OR REPLACE FUNCTION private.vat_work() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
declare v_robot uuid;
begin
  if new.vat_turnover_at is distinct from old.vat_turnover_at and new.vat_turnover_err is null and new.vat_turnover is not null
     and new.tax_regime = 'general' and new.vat_payer = false and new.archived_at is null then
    select id into v_robot from public.robots where code = 'vat_threshold';
    if v_robot is not null then
      insert into public.robot_work(company_id, robot_id, task, day, minutes)
      values (new.id, v_robot, 'vat', (new.vat_turnover_at at time zone 'Asia/Qyzylorda')::date, (select human_minutes from public.robots where id = v_robot))
      on conflict do nothing;
    end if;
  end if;
  return new;
end $function$;
-- cron: vat-threshold-daily '10 2 * * *' → select private.vat_check_kick(null)
-- Событий (events) о пороге НДС SQL не пишет — события, если есть, пишет robot-1c (vatCheck); иначе кабинет показывает vat_turnover.
