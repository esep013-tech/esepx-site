-- 03.12.2026 — ежедневная сверка основного ОКЭД ТОО с реестром (решение Жанны, карточка docs/tasks/2026-12-03-novyy-god-funkcii.md, переделка 8).
-- Только фирмы с подключённым «Контролем порога НДС» или «Контролем порога СНР» (private.threshold_on из 20261203_vat_threshold_on.sql —
-- этот файл по алфавиту идёт после него). Кабинет сам ОКЭД в «Реквизитах» не меняет: при расхождении — задача пользователям фирмы
-- подтвердить через «Сверить с госпорталами» (это прежний механизм: registry_apply вносит ОКЭД, registry_task ставит
-- «Реквизиты: внести или сверить в 1С»). Повторная задача на то же расхождение — только когда прежняя закрыта.
-- Расчёт — функция registry {oked_daily: true} (по ключу сервера), запуск — cron. Адрес функций — private.settings functions_url
-- (в каждом проекте свой, как в 20261203_uipath_queue.sql); не задан — cron молчит. Идемпотентно.

-- 1. Какие фирмы сверять: ТОО (БИН — 5-я цифра 4–6), не в архиве, контролёр порога подключён
create or replace function public.oked_daily_firms() returns table (id uuid, name text, bin text, requisites jsonb)
 language plpgsql stable security definer set search_path to '' as $function$
begin
  return query
    select c.id, c.name, c.bin, c.requisites from public.companies c
     where c.archived_at is null and coalesce(c.bin, '') ~ '^\d{4}[456]\d{7}$'
       and (private.threshold_on(c.id, 'vat_threshold') or private.threshold_on(c.id, 'snr_threshold'))
     order by c.name;
end $function$;
revoke all on function public.oked_daily_firms() from public, anon, authenticated;
grant execute on function public.oked_daily_firms() to service_role;

-- 2. Задача «основной ОКЭД в реестре изменился» — владельцу, главному бухгалтеру и сопровождению фирмы (кто может принять сверку);
--    никого нет — администраторам ESEP. Пока такая задача по фирме и новому коду открыта — новую не ставим. Возвращает число новых задач.
create or replace function public.oked_change_task(p_company uuid, p_old text, p_new text, p_code text) returns integer
 language plpgsql security definer set search_path to '' as $function$
declare c record; a record; kid uuid; n int := 0; k text := 'oked:' || p_company || ':' || coalesce(p_code, '') || ':';
begin
  select id, name into c from public.companies where id = p_company and archived_at is null;
  if c.id is null then return 0; end if;
  if exists (select 1 from public.user_tasks t where t.auto_key like k || '%' and t.status <> 'done') then return 0; end if;
  for a in
    select m.user_id from public.memberships m
     where m.company_id = p_company and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)
    union
    select pa.user_id from public.platform_admins pa
     where not exists (select 1 from public.memberships m where m.company_id = p_company
                        and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role))
  loop
    kid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
    values ('Реквизиты: основной ОКЭД в реестре изменился — ' || c.name,
            'В реестре основной ОКЭД фирмы изменился: было ' || coalesce(nullif(p_old, ''), 'не заполнен') || ', стало ' || p_new || '. Подтвердите изменение.' || E'\n'
              || 'Откройте [«Реквизиты»](#req), у фирмы нажмите «⟳ Сверить с госпорталами», отметьте «Основной ОКЭД» и нажмите «Принять отмеченное» — '
              || 'ОКЭД внесётся в «Реквизиты», а с галочкой «в задачу «внести или сверить в 1С»» появится задача «Реквизиты: внести или сверить в 1С» — сменить ОКЭД в 1С и других местах. '
              || 'Проверка запрещённых для СНР ОКЭД пересчитается сразу.',
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false,
            k || to_char(now() at time zone 'Asia/Almaty', 'YYYYMMDDHH24MISS') || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); n := n + 1; end if;
  end loop;
  return n;
end $function$;
revoke all on function public.oked_change_task(uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.oked_change_task(uuid, text, text, text) to service_role;

-- 3. Толчок раз в день: функция registry {oked_daily: true}
create or replace function private.oked_daily_kick() returns void language plpgsql security definer set search_path to '' as $function$
declare v_key text; v_url text;
begin
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return; end if;
  perform net.http_post(url := v_url || '/registry',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('oked_daily', true), timeout_milliseconds := 10000);
end $function$;
revoke all on function private.oked_daily_kick() from public, anon, authenticated;

-- 06:30 по Казахстану (01:30 UTC), до начала рабочего дня
do $$ begin
  if not exists (select 1 from cron.job where jobname = 'oked-daily') then
    perform cron.schedule('oked-daily', '30 1 * * *', 'select private.oked_daily_kick()');
  end if;
end $$;
