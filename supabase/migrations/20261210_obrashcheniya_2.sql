-- Обращения в ESEP, этап 2 (карточка docs/tasks/2026-12-09-forma-obrashcheniy.md; решения Жанны 09.12.2026):
-- сводка администраторам в Telegram раз в день в 18:00 Алматы, срочные («Ошибка» + «не могу работать») — сразу;
-- в Telegram — без текстов обращений: номер, вид, «Фирма №N», ссылка на «Управление → Обращения»;
-- «Сделано в версии …» — строкой в миграции сигнала версии (private.fb_done_in); залежавшиеся (больше 3 рабочих дней в «Принято»);
-- подсказки похожих обращений администратору (pg_trgm); удаление вложений по срокам (90 / 30 дней) — функцией fb-clean через Storage API.
-- Применять после 20261209_obrashcheniya.sql. Повторный запуск безопасен. Адресов проектов и ключей в файле нет.

-- ===== 1. pg_trgm — для подсказок похожих; нет расширения — подсказок просто нет =====
do $$ begin
  if not exists (select 1 from pg_extension where extname = 'pg_trgm') then
    begin
      create extension pg_trgm with schema extensions;
    exception when others then
      raise notice 'pg_trgm не установлен: %', sqlerrm;
    end;
  end if;
end $$;

-- ===== 2. Столбцы =====
alter table public.feedback add column if not exists urgent_sent_at timestamptz;   -- срочное ушло администраторам в Telegram
alter table public.feedback add column if not exists files_purged_at timestamptz;  -- вложения удалены по сроку хранения

-- ===== 3. Помощники =====
-- рабочих дней после даты (не считая сам день) по сегодня включительно — по производственному календарю private.is_workday
create or replace function private.fb_workdays_since(p_at timestamptz)
 returns integer language plpgsql stable security definer set search_path = '' as $function$
declare d date := (p_at at time zone 'Asia/Almaty')::date; t date := (now() at time zone 'Asia/Almaty')::date; n integer := 0; i integer := 0;
begin
  if p_at is null then return 0; end if;
  while d < t and i < 400 loop d := d + 1; i := i + 1; if private.is_workday(d) then n := n + 1; end if; end loop;
  return n;
end $function$;
revoke all on function private.fb_workdays_since(timestamptz) from public, anon, authenticated;

-- «Фирма №12 «метка»» — как _shared/tg_admin.ts firmRef; без фирмы — null
create or replace function private.fb_firm(p_company uuid)
 returns text language sql stable security definer set search_path = '' as $function$
  select 'Фирма №' || coalesce(c.short_no::text, '?') || coalesce(' «' || nullif(btrim(c.notify_label), '') || '»', '') from public.companies c where c.id = p_company;
$function$;
revoke all on function private.fb_firm(uuid) from public, anon, authenticated;

create or replace function private.fb_kind_name(p_kind text)
 returns text language sql immutable set search_path = '' as $function$
  select case p_kind when 'idea' then 'Идея' when 'complaint' then 'Ошибка' when 'file' then 'Не распознан файл' when 'question' then 'Вопрос' when 'request' then 'Запрос' else p_kind end;
$function$;
revoke all on function private.fb_kind_name(text) from public, anon, authenticated;

-- раздел кабинета по адресу: фирма без id («f-<id>/bank» → «f/bank», «f-<id>/rb/<робот>» → «f/rb/<робот>»), иначе — первая часть адреса
create or replace function private.fb_section(p_page text)
 returns text language sql immutable set search_path = '' as $function$
  select case when coalesce(p_page, '') ~ '^f-[0-9a-f-]{36}'
              then 'f/' || coalesce(nullif(case when split_part(p_page, '/', 2) = 'rb' then 'rb/' || split_part(p_page, '/', 3) else split_part(p_page, '/', 2) end, ''), '')
              else split_part(coalesce(p_page, ''), '/', 1) end;
$function$;
revoke all on function private.fb_section(text) from public, anon, authenticated;

-- залежалось: основное, «Принято» больше 3 рабочих дней с поступления (или с последнего ответа автора на «Нужны уточнения»)
create or replace function private.fb_stale_days(p_status text, p_parent uuid, p_created timestamptz, p_updated timestamptz)
 returns integer language sql stable security definer set search_path = '' as $function$
  select case when p_status = 'new' and p_parent is null then private.fb_workdays_since(greatest(p_created, coalesce(p_updated, p_created))) else 0 end;
$function$;
revoke all on function private.fb_stale_days(text, uuid, timestamptz, timestamptz) from public, anon, authenticated;

-- ===== 4. Telegram администраторам — через tg-send {admin_text} (_shared/tg_admin.ts: без названий фирм и людей, выключатель tg_admin).
--         Каждая отправка записывается в private.settings 'fb_tg_last:<вид>' (время, номер запроса pg_net, текст) — по нему видно, что ушло;
--         ответ tg-send — net._http_response по номеру запроса (на тесте секрета бота нет — там «нет TELEGRAM_BOT_TOKEN», ничего не уходит).
create or replace function private.fb_tg(p_text text, p_kind text)
 returns bigint language plpgsql security definer set search_path = '' as $function$
declare v_key text; v_url text; v_req bigint;
begin
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is not null and v_url is not null then
    v_req := net.http_post(url := v_url || '/tg-send',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
      body := jsonb_build_object('admin_text', p_text, 'link', 'admin/feedback'), timeout_milliseconds := 10000);
  end if;
  insert into private.settings (k, v) values ('fb_tg_last:' || p_kind, jsonb_build_object('at', now(), 'req', v_req, 'text', p_text)::text)
  on conflict (k) do update set v = excluded.v;
  return v_req;
exception when others then
  return null;   -- Telegram не должен мешать обращениям
end $function$;
revoke all on function private.fb_tg(text, text) from public, anon, authenticated;

-- ===== 5. Срочное — сразу: «Ошибка» со срочностью «не могу работать» (новое или анкета поверх автозаписи), один раз на обращение =====
create or replace function private.fb_urgent()
 returns trigger language plpgsql security definer set search_path = '' as $function$
declare v_main bigint;
begin
  if new.kind = 'complaint' and new.urgency = 'cant' and new.urgent_sent_at is null and new.status not in ('done', 'rejected', 'withdrawn') then
    if new.parent_id is not null then select no into v_main from public.feedback where id = new.parent_id; end if;
    perform private.fb_tg('🔴 Срочно: обращение №' || new.no || ' · Ошибка · «не могу работать»'
      || ' · ' || coalesce(private.fb_firm(new.company_id), 'без фирмы')
      || coalesce(' · присоединено к №' || v_main, ''), 'urgent');
    update public.feedback set urgent_sent_at = now() where id = new.id;
  end if;
  return null;
end $function$;
revoke all on function private.fb_urgent() from public, anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_trigger where tgrelid = 'public.feedback'::regclass and tgname = 'feedback_urgent') then
    create trigger feedback_urgent after insert or update of urgency, kind on public.feedback
      for each row execute function private.fb_urgent();
  end if;
end $$;

-- ===== 6. Сводка за период: только номер, вид, срочность, «Фирма №N»; без текстов. Пусто — null (не шлём) =====
create or replace function private.fb_digest_text(p_from timestamptz, p_to timestamptz)
 returns text language plpgsql stable security definer set search_path = '' as $function$
declare L text[] := '{}'; n_new integer; n_list integer := 0; r record; v_kinds text; n_join integer; v_join text; n_wd integer; v_stale text; n_stale integer;
begin
  select coalesce(sum(k), 0), string_agg(lower(private.fb_kind_name(kind)) || ' ' || k, ', ' order by min_no)
    into n_new, v_kinds
    from (select kind, count(*) k, min(no) min_no from public.feedback
           where created_at >= p_from and created_at < p_to and parent_id is null and status <> 'withdrawn' group by kind) s;
  select count(*), string_agg('№' || m_no || ' +' || k, ', ' order by m_no) into n_join, v_join
    from (select m.no m_no, count(*) k from public.feedback f join public.feedback m on m.id = f.parent_id
           where f.created_at >= p_from and f.created_at < p_to and f.status <> 'withdrawn' group by m.no) s;
  select count(*) into n_wd from public.feedback where withdrawn_at >= p_from and withdrawn_at < p_to;
  select count(*), string_agg('№' || no || ' (' || d || ' раб. дн.)', ', ' order by no) into n_stale, v_stale
    from (select no, private.fb_stale_days(status, parent_id, created_at, updated_at) d from public.feedback where status = 'new' and parent_id is null) s
   where d > 3;

  if coalesce(n_new, 0) = 0 and coalesce(n_join, 0) = 0 and n_wd = 0 and coalesce(n_stale, 0) = 0 then return null; end if;

  L := L || ('📨 Обращения в ESEP за ' || to_char(p_to at time zone 'Asia/Almaty', 'DD.MM') || ' (с ' || to_char(p_from at time zone 'Asia/Almaty', 'DD.MM HH24:MI') || ')');
  L := L || ('Новых: ' || coalesce(n_new, 0) || coalesce(' — ' || v_kinds, ''));
  for r in select no, kind, urgency, company_id, auto from public.feedback
            where created_at >= p_from and created_at < p_to and parent_id is null and status <> 'withdrawn'
            order by (kind = 'complaint' and urgency = 'cant') desc, no limit 15 loop
    L := L || ('• №' || r.no || ' · ' || private.fb_kind_name(r.kind)
      || case r.urgency when 'cant' then ' · не могу работать' when 'blocks' then ' · мешает работать' else '' end
      || case when r.auto then ' · запись кабинета' else '' end
      || ' · ' || coalesce(private.fb_firm(r.company_id), 'без фирмы'));
    n_list := n_list + 1;
  end loop;
  if n_new > n_list then L := L || ('… и ещё ' || (n_new - n_list)); end if;
  if coalesce(n_join, 0) > 0 then L := L || ('+1 к прежним: ' || v_join); end if;
  if n_wd > 0 then L := L || ('Отозвано авторами: ' || n_wd); end if;
  if coalesce(n_stale, 0) > 0 then L := L || ('⏳ Ждут ответа больше 3 рабочих дней: ' || n_stale || ' — ' || v_stale); end if;
  return array_to_string(L, E'\n');
end $function$;
revoke all on function private.fb_digest_text(timestamptz, timestamptz) from public, anon, authenticated;

-- раз в день в 18:00 Алматы: период — с прошлой сводки (первый раз — сутки); пустую не шлём, но период сдвигаем
create or replace function private.fb_digest_tick()
 returns text language plpgsql security definer set search_path = '' as $function$
declare v_from timestamptz; v_to timestamptz := now(); v_text text;
begin
  begin select v::timestamptz into v_from from private.settings where k = 'fb_digest_at'; exception when others then v_from := null; end;
  v_from := coalesce(v_from, v_to - interval '1 day');
  v_text := private.fb_digest_text(v_from, v_to);
  if v_text is not null then perform private.fb_tg(v_text, 'digest'); end if;
  insert into private.settings (k, v) values ('fb_digest_at', v_to::text) on conflict (k) do update set v = excluded.v;
  return v_text;
end $function$;
revoke all on function private.fb_digest_tick() from public, anon, authenticated;

do $$ declare v_id bigint; begin
  select jobid into v_id from cron.job where jobname = 'fb-digest-18';
  if v_id is null then
    perform cron.schedule('fb-digest-18', '0 13 * * *', 'select private.fb_digest_tick()');   -- 13:00 UTC = 18:00 Алматы
  else
    perform cron.alter_job(v_id, schedule := '0 13 * * *');
  end if;
end $$;

-- ===== 7. «Сделано в версии …» — из миграции сигнала версии (выпускающий):
--   select private.fb_done_in('2026-12-15.1', array[12, 40]);
-- Номер присоединённого — ставится его основному; закрытые («Сделано», «Не будем делать», «Отозвано») не трогаются.
-- Статус и версия уходят присоединённым (триггер feedback_to_children), авторы видят «Сделано в версии …» и цифру у «Мои обращения». =====
create or replace function private.fb_done_in(p_ver text, p_nos bigint[])
 returns integer language plpgsql security definer set search_path = '' as $function$
declare n integer;
begin
  if nullif(btrim(coalesce(p_ver, '')), '') is null then raise exception 'fb_done_in: версия'; end if;
  with m as (select distinct coalesce(f.parent_id, f.id) id from public.feedback f where f.no = any(coalesce(p_nos, '{}')))
  update public.feedback x set status = 'done', done_ver = btrim(p_ver)
    from m where x.id = m.id and x.status not in ('done', 'rejected', 'withdrawn');
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function private.fb_done_in(text, bigint[]) from public, anon, authenticated;

-- ===== 8. Подсказки администратору: похожие по тексту (тот же вид и раздел, открытые основные, сходство ≥ 0,45) и сколько рабочих дней ждёт =====
-- Ответ: {similar: {<id>: [{id, no, s}]}, stale: {<id>: <раб. дней>}}; пользователю не отдаётся (только администратор).
create or replace function public.fb_admin_hints(p_ids uuid[])
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare v_nsp text; v_sim jsonb := '{}'; v_stale jsonb;
begin
  if not private.is_admin() then raise exception 'Нет доступа' using errcode = '42501'; end if;
  if coalesce(array_length(p_ids, 1), 0) = 0 then return jsonb_build_object('similar', '{}'::jsonb, 'stale', '{}'::jsonb); end if;
  p_ids := p_ids[1:200];
  select coalesce(jsonb_object_agg(id, d), '{}') into v_stale
    from (select id, private.fb_stale_days(status, parent_id, created_at, updated_at) d from public.feedback where id = any(p_ids)) s where d > 3;
  select n.nspname into v_nsp from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pg_trgm';
  if v_nsp is not null then
    execute format($q$
      select coalesce(jsonb_object_agg(a.id, x.j), '{}')
        from public.feedback a
        cross join lateral (
          select jsonb_agg(jsonb_build_object('id', b.id, 'no', b.no, 's', round(b.s::numeric, 2)) order by b.s desc) j
            from (select b.id, b.no, %1$I.similarity(a.body, b.body) s from public.feedback b
                   where b.id <> a.id and b.parent_id is null and b.kind = a.kind and b.status in ('new', 'in_work', 'need_info')
                     and private.fb_section(b.page) = private.fb_section(a.page) and %1$I.similarity(a.body, b.body) >= 0.45
                   order by 3 desc limit 3) b) x
       where a.id = any($1) and a.parent_id is null and a.kind <> 'request' and a.status in ('new', 'in_work', 'need_info') and x.j is not null$q$, v_nsp)
      into v_sim using p_ids;
  end if;
  return jsonb_build_object('similar', coalesce(v_sim, '{}'::jsonb), 'stale', coalesce(v_stale, '{}'::jsonb));
end $function$;
revoke all on function public.fb_admin_hints(uuid[]) from public, anon;
grant execute on function public.fb_admin_hints(uuid[]) to authenticated, service_role;

-- ===== 9. Сроки хранения вложений: 90 дней после «Сделано» / «Не будем делать» / «Отозвано»; у «Не распознан файл» — 30 дней после «Образец разобран»;
--         файлы без строки вложения (fb_attach не прошёл) — через 2 дня.
--         Удаляет функция fb-clean через Storage API (не delete из storage.objects — на своём сервере файл остался бы на диске);
--         здесь — только список и отметка после удаления. Текст обращения хранится. =====
-- что вышло по сроку: вложения по правилам выше + «сироты» — объекты бакета без строки вложения (загружены, но fb_attach не прошёл), старше 2 дней
create or replace function private.fb_purge_paths(p_limit integer)
 returns setof text language sql stable security definer set search_path = '' as $function$
  select path from (
    select ff.path, ff.created_at from public.feedback_files ff
      join public.feedback f on f.id = ff.feedback_id
      left join public.feedback m on m.id = coalesce(f.parent_id, f.id)
     where (f.status in ('done', 'rejected', 'withdrawn') and f.closed_at < now() - interval '90 days')
        or (m.kind = 'file' and m.sample_done_at < now() - interval '30 days')
    union all
    select o.name, o.created_at from storage.objects o
     where o.bucket_id = 'fb-files' and o.created_at < now() - interval '2 days'
       and not exists (select 1 from public.feedback_files ff where ff.path = o.name)) s
  order by created_at limit least(greatest(coalesce(p_limit, 500), 1), 1000);
$function$;
revoke all on function private.fb_purge_paths(integer) from public, anon, authenticated;

create or replace function public.fb_purge_list(p_limit integer default 500)
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select coalesce(jsonb_agg(p), '[]'::jsonb) from private.fb_purge_paths(p_limit) p;
$function$;
revoke all on function public.fb_purge_list(integer) from public, anon, authenticated;
grant execute on function public.fb_purge_list(integer) to service_role;

-- после удаления через Storage API: строки вложений — только тех, чьих объектов в бакете уже нет
create or replace function public.fb_purge_done(p_paths text[])
 returns integer language plpgsql security definer set search_path = '' as $function$
declare n integer;
begin
  with d as (
    delete from public.feedback_files ff where ff.path = any(coalesce(p_paths, '{}'))
       and not exists (select 1 from storage.objects o where o.bucket_id = 'fb-files' and o.name = ff.path)
    returning ff.feedback_id)
  update public.feedback f set files_purged_at = now() where f.id in (select feedback_id from d);
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function public.fb_purge_done(text[]) from public, anon, authenticated;
grant execute on function public.fb_purge_done(text[]) to service_role;

-- 02:40 Алматы (21:40 UTC): вызов fb-clean по ключу сервера; адрес функций не задан — не вызываем
create or replace function private.fb_clean_kick()
 returns bigint language plpgsql security definer set search_path = '' as $function$
declare v_key text; v_url text;
begin
  if not exists (select 1 from private.fb_purge_paths(1)) then return null; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return null; end if;
  return net.http_post(url := v_url || '/fb-clean',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := '{}'::jsonb, timeout_milliseconds := 60000);
end $function$;
revoke all on function private.fb_clean_kick() from public, anon, authenticated;

do $$ declare v_id bigint; begin
  select jobid into v_id from cron.job where jobname = 'fb-files-clean';
  if v_id is null then
    perform cron.schedule('fb-files-clean', '40 21 * * *', 'select private.fb_clean_kick()');
  else
    perform cron.alter_job(v_id, schedule := '40 21 * * *');
  end if;
end $$;

-- проверка:
--   select private.fb_digest_text(now() - interval '1 day', now());          -- текст сводки (без отправки)
--   select v from private.settings where k like 'fb_tg_last:%';               -- что ушло в Telegram и номер запроса pg_net
--   select status_code, content from net._http_response where id = <req>;    -- ответ tg-send
--   select jobname, schedule from cron.job where jobname in ('fb-digest-18', 'fb-files-clean');
