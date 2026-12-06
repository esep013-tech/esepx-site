-- 05.12.2026 Реквизиты из кабинета статистики, доработка после проверки Жанной (карточка docs/tasks/2026-12-05-rekvizity-iz-statistiki.md,
-- раздел «Круг 3 — после живой проверки»). Повторяемая: create or replace; исправление данных — по условию, второй прогон ничего не меняет.
--  1. Юридический адрес из статистики в «Реквизиты» не берём (только КГД/госреестр): stat_card_save больше не заполняет addr_legal,
--     stat_apply его не принимает. В снимке адрес остаётся (показ).
--  2. Статистика — самый низкий приоритет (дополнение Жанны 18:05): то, что есть в госреестре (companies.registry: дата регистрации,
--     руководитель, основной ОКЭД), статистика не заполняет и не предлагает; у ТОО с основным ОКЭД из реестра — первая строка ОКЭД из реестра,
--     из статистики — только дополнительные.
--  3. Предложение «сверьте»: когда робот прислал отличающееся или заполнил пустое — задача владельцу, главному бухгалтеру и сопровождению
--     фирмы (как у госреестра, oked_change_task): «Реквизиты из статистики: N полей — проверить и принять» со ссылкой на «Реквизиты» фирмы.
--     Пока такая задача по фирме открыта — новую не ставим; одинаковый снимок повторно задачу не ставит.
--  3а. «Сверено» (stat_seen) и «Принять» (stat_apply) запоминают снимок: stat_card.seen_at; строка на Главной и «⚠» больше не показываются,
--     пока робот не принесёт снимок с другими данными (stat_card_save сбрасывает seen_at только при новых ОКЭД / дате / руководителе).
--     Открытые задачи «Реквизиты из статистики» фирмы при этом закрываются (private.stat_task_close).
--  4. Исправление уже записанного: addr_legal, заполненный из статистики, убираем из «Реквизитов»; руководитель КАПСОМ — в обычный регистр.

-- ФИО КАПСОМ → «Утебаева Жанна Ивановна» (оглы/кызы/улы — строчными); набранное в обычном регистре не меняем
create or replace function private.stat_person_case(p text) returns text
language sql immutable set search_path to '' as $function$
  select case when p is null or p !~ '[[:alpha:]]' or p <> upper(p) then p else (
    select string_agg(case when w.n > 1 and lower(w.x) in ('оглы', 'оглу', 'кызы', 'гызы', 'улы', 'ұлы', 'қызы', 'уулу') then lower(w.x) else initcap(w.x) end, ' ' order by w.n)
      from regexp_split_to_table(regexp_replace(trim(p), '\s+', ' ', 'g'), ' ') with ordinality w(x, n)) end;
$function$;
revoke all on function private.stat_person_case(text) from public, anon, authenticated;

-- сравнение текста как в кабинете (rgNorm): регистр, ё, кавычки и знаки, пробелы
create or replace function private.stat_norm(p text) returns text
language sql immutable set search_path to '' as $function$
  select trim(regexp_replace(regexp_replace(replace(lower(coalesce(p, '')), 'ё', 'е'), '[«»"''“”.,]', ' ', 'g'), '\s+', ' ', 'g'));
$function$;
revoke all on function private.stat_norm(text) from public, anon, authenticated;

-- что из снимка статистики отличается от «Реквизитов» (с учётом госреестра — он главнее): ключи oked / reg_date / dir_name
create or replace function private.stat_diff_keys(p_req jsonb, p_reg jsonb, p_card jsonb) returns text[]
language plpgsql immutable set search_path to '' as $function$
declare out text[] := '{}'; f jsonb; sc text[]; qc text[]; rm text;
begin
  f := case when jsonb_typeof(p_req -> 'f') = 'object' then p_req -> 'f' else '{}'::jsonb end;
  select coalesce(array_agg(x.v ->> 0 order by x.n), '{}') into sc from jsonb_array_elements(private.stat_oked_clean(p_card -> 'oked')) with ordinality x(v, n);
  select coalesce(array_agg(x.v ->> 0 order by x.n), '{}') into qc from jsonb_array_elements(private.stat_oked_clean(p_req -> 'oked')) with ordinality x(v, n);
  rm := case when coalesce(p_reg ->> 'kind', '') <> 'IP' and coalesce(p_reg ->> 'oked_code', '') ~ '^\d{5}$' then p_reg ->> 'oked_code' end;
  if cardinality(sc) > 0 then
    if rm is not null then   -- ТОО с основным из реестра: дополнительные = все коды статистики, кроме основного из реестра
      if array(select unnest(sc) except select rm order by 1) is distinct from array(select unnest(qc[2:]) except select rm order by 1) then out := out || 'oked'::text; end if;
    elsif sc[1] is distinct from qc[1] or array(select unnest(sc[2:]) order by 1) is distinct from array(select unnest(qc[2:]) order by 1) then out := out || 'oked'::text;
    end if;
  end if;
  if coalesce(p_reg ->> 'reg_date', '') = '' and coalesce(p_card ->> 'reg_date', '') ~ '^\d{4}-\d{2}-\d{2}$'
     and coalesce(f ->> 'reg_date', '') <> p_card ->> 'reg_date' then out := out || 'reg_date'::text; end if;
  if coalesce(p_reg ->> 'director', '') = '' and private.stat_norm(p_card ->> 'director') <> ''
     and private.stat_norm(f ->> 'dir_name') <> private.stat_norm(p_card ->> 'director') then out := out || 'dir_name'::text; end if;
  return out;
end $function$;
revoke all on function private.stat_diff_keys(jsonb, jsonb, jsonb) from public, anon, authenticated;

-- задача «Реквизиты из статистики: N полей — проверить и принять» (по образцу oked_change_task); возвращает число новых задач
create or replace function private.stat_change_task(p_company uuid, p_keys text[]) returns integer
language plpgsql security definer set search_path to '' as $function$
declare c record; a record; kid uuid; n int := 0; k text := 'stat:' || p_company || ':'; cnt int := cardinality(p_keys); what text;
begin
  if cnt = 0 then return 0; end if;
  select id, name into c from public.companies where id = p_company and archived_at is null;
  if c.id is null then return 0; end if;
  if exists (select 1 from public.user_tasks t where t.auto_key like k || '%' and t.status <> 'done') then return 0; end if;
  select string_agg(case x when 'oked' then 'ОКЭД' when 'reg_date' then 'дата регистрации' when 'dir_name' then 'руководитель' else x end, ', ') into what
    from unnest(p_keys) x;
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
    values ('Реквизиты из статистики: ' || cnt || ' ' || case when cnt % 10 = 1 and cnt % 100 <> 11 then 'поле' when cnt % 10 between 2 and 4 and cnt % 100 not between 12 and 14 then 'поля' else 'полей' end
              || ' — проверить и принять · ' || c.name,
            'Робот «Статистика» принёс из кабинета статистики данные фирмы, которые отличаются от «Реквизитов» или заполнили пустое: ' || what || '.' || E'\n'
              || 'Откройте [«Реквизиты» фирмы](#f-' || p_company || '/team): в блоке «📊 Из кабинета статистики» видно, что пришло. '
              || 'Заполненное само проверьте и нажмите «Сверено»; отличающееся — «⟳ Сверить с госпорталами», отметьте пункты «Статистика» и «Принять отмеченное». '
              || 'Данные госреестра и КГД главнее статистики — их статистика не меняет.',
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false,
            k || to_char(now() at time zone 'Asia/Almaty', 'YYYYMMDDHH24MISS') || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); n := n + 1; end if;
  end loop;
  return n;
end $function$;
revoke all on function private.stat_change_task(uuid, text[]) from public, anon, authenticated;

-- закрыть открытые задачи «Реквизиты из статистики» фирмы (после «Сверено» / «Принять отмеченное»)
create or replace function private.stat_task_close(p_company uuid) returns void
language sql security definer set search_path to '' as $function$
  update public.user_tasks t set status = 'done', done_at = now()
   where t.auto_key like 'stat:' || p_company || ':%' and t.status <> 'done';
$function$;
revoke all on function private.stat_task_close(uuid) from public, anon, authenticated;

-- те же ли данные в снимке (ОКЭД, дата регистрации, руководитель) — для seen_at и повторной задачи
create or replace function private.stat_same(p_prev jsonb, p_card jsonb) returns boolean
language sql immutable set search_path to '' as $function$
  select p_prev is not null
     and private.stat_oked_clean(p_prev -> 'oked') = private.stat_oked_clean(p_card -> 'oked')
     and coalesce(p_prev ->> 'reg_date', '') = coalesce(p_card ->> 'reg_date', '')
     and private.stat_norm(p_prev ->> 'director') = private.stat_norm(p_card ->> 'director');
$function$;
revoke all on function private.stat_same(jsonb, jsonb) from public, anon, authenticated;

-- снимок от робота + автозаполнение пустых полей «Реквизитов» (ОКЭД, дата регистрации, руководитель — не адрес) с самым низким приоритетом:
-- что дал госреестр, статистика не заполняет. Только service_role (robot-api). Возвращает {filled:[…], diff:[…], tasks:N}.
create or replace function public.stat_card_save(p_company uuid, p_card jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; filled text[] := '{}'; was jsonb; prev jsonb; reg jsonb; k text; src text; rm text; diff text[]; tn int := 0;
begin
  if p_card is null or jsonb_typeof(p_card) <> 'object' then raise exception 'Нужен снимок (объект)'; end if;
  if length(p_card::text) > 60000 then raise exception 'Снимок больше 60 КБ'; end if;
  select coalesce(c.requisites, '{}'::jsonb), c.stat_card -> 'filled', c.stat_card, coalesce(c.registry, '{}'::jsonb) into req, was, prev, reg
    from public.companies c where c.id = p_company for update;
  if not found then raise exception 'Фирма не найдена'; end if;
  f := case when jsonb_typeof(req -> 'f') = 'object' then req -> 'f' else '{}'::jsonb end;
  ok := private.stat_oked_clean(p_card -> 'oked');
  if jsonb_array_length(ok) > 0 and private.stat_oked_empty(req -> 'oked') then
    -- у ТОО основной ОКЭД из реестра главнее: первая строка — из реестра, дальше дополнительные из статистики
    rm := case when coalesce(reg ->> 'kind', '') <> 'IP' and coalesce(reg ->> 'oked_code', '') ~ '^\d{5}$' then reg ->> 'oked_code' end;
    req := req || jsonb_build_object('oked', case when rm is null then ok
             else private.stat_oked_clean(jsonb_build_array(jsonb_build_array(rm, coalesce(reg ->> 'oked', ''))) || ok) end);
    filled := filled || 'oked'::text;
  end if;
  -- ключ «Реквизитов» ← ключ снимка; адрес не берём (только КГД/госреестр); то, что есть в госреестре, — не трогаем
  foreach k in array array['reg_date', 'dir_name'] loop
    if coalesce(reg ->> (case k when 'dir_name' then 'director' else k end), '') <> '' then continue; end if;
    src := trim(coalesce(p_card ->> (case k when 'dir_name' then 'director' else k end), ''));
    if k = 'reg_date' and src !~ '^\d{4}-\d{2}-\d{2}$' then src := ''; end if;
    if k = 'dir_name' then src := private.stat_person_case(src); end if;
    if src <> '' and coalesce(trim(f ->> k), '') = '' then
      f := f || jsonb_build_object(k, left(src, 500)); filled := filled || k;
    end if;
  end loop;
  if cardinality(filled) > 0 then req := req || jsonb_build_object('f', f); end if;
  update public.companies c
     set stat_card = (p_card - 'oked' - 'filled' - 'seen_at')
           -- «Сверено» остаётся в силе, пока данные те же; новые данные — снова предложение проверить
           || case when private.stat_same(prev, p_card || jsonb_build_object('oked', ok)) and prev ? 'seen_at' then jsonb_build_object('seen_at', prev -> 'seen_at') else '{}'::jsonb end
           || jsonb_build_object('oked', ok, 'filled',
           (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from (
              select jsonb_array_elements_text(case when jsonb_typeof(was) = 'array' then was else '[]'::jsonb end) x
              union select unnest(filled)) u)),
         stat_card_at = now(),
         requisites = case when cardinality(filled) > 0 then req else c.requisites end
   where c.id = p_company;
  -- предложение «сверьте»: заполнилось само или отличается; одинаковый с прошлым снимок без заполнения задачу не ставит
  diff := private.stat_diff_keys(req, reg, p_card || jsonb_build_object('oked', ok));
  if cardinality(filled) > 0
     or (cardinality(diff) > 0 and not private.stat_same(prev, p_card || jsonb_build_object('oked', ok))) then
    tn := private.stat_change_task(p_company, array(select distinct x from unnest(filled || diff) x order by 1));
  end if;
  return jsonb_build_object('filled', to_jsonb(filled), 'diff', to_jsonb(diff), 'tasks', tn);
end $function$;
revoke all on function public.stat_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.stat_card_save(uuid, jsonb) to service_role;

-- принять пункты статистики из «⟳ Сверить с госпорталами»: oked_list / oked_extra, reg_date, dir_name (адрес — нет, только КГД/госреестр).
-- Права — req_edit (владелец, главный бухгалтер, сопровождение) или администратор ESEP. Возвращает requisites.
create or replace function public.stat_apply(p_company uuid, p_fields jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; v text; k text; reg jsonb; first jsonb;
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Менять реквизиты могут владелец, главный бухгалтер и сопровождение';
  end if;
  if p_fields is null or jsonb_typeof(p_fields) <> 'object' then raise exception 'Нечего принимать'; end if;
  select coalesce(c.requisites, '{}'::jsonb), c.registry into req, reg from public.companies c where c.id = p_company for update;
  if not found then raise exception 'Фирма не найдена'; end if;
  f := case when jsonb_typeof(req -> 'f') = 'object' then req -> 'f' else '{}'::jsonb end;
  if p_fields ? 'oked_extra' then
    first := private.stat_oked_clean(jsonb_build_array(req -> 'oked' -> 0)) -> 0;
    if first is null and coalesce(reg ->> 'oked_code', '') ~ '^\d{5}$' then first := jsonb_build_array(reg ->> 'oked_code', coalesce(reg ->> 'oked', '')); end if;
    ok := private.stat_oked_clean(case when first is null then '[]'::jsonb else jsonb_build_array(first) end
                                  || case when jsonb_typeof(p_fields -> 'oked_extra') = 'array' then p_fields -> 'oked_extra' else '[]'::jsonb end);
    if jsonb_array_length(ok) = 0 then raise exception 'Список ОКЭД пуст или коды не из 5 цифр'; end if;
    req := req || jsonb_build_object('oked', ok);
  elsif p_fields ? 'oked_list' then
    ok := private.stat_oked_clean(p_fields -> 'oked_list');
    if jsonb_array_length(ok) = 0 then raise exception 'Список ОКЭД пуст или коды не из 5 цифр'; end if;
    req := req || jsonb_build_object('oked', ok);
  end if;
  foreach k in array array['reg_date', 'dir_name'] loop
    if p_fields ? k then
      v := trim(coalesce(p_fields ->> k, ''));
      if v = '' then continue; end if;
      if k = 'reg_date' and v !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Дата регистрации — в виде гггг-мм-дд'; end if;
      if k = 'dir_name' then v := private.stat_person_case(v); end if;
      f := f || jsonb_build_object(k, left(v, 500));
    end if;
  end loop;
  req := req || jsonb_build_object('f', f);
  update public.companies c set requisites = req,
         stat_card = case when c.stat_card is null then null else c.stat_card || jsonb_build_object('filled', '[]'::jsonb, 'seen_at', now()) end
   where c.id = p_company;
  perform private.stat_task_close(p_company);
  return req;
end $function$;
revoke all on function public.stat_apply(uuid, jsonb) from public, anon;
grant execute on function public.stat_apply(uuid, jsonb) to authenticated, service_role;

-- «Сверено»: проверил, принимать не нужно — снимает «заполнились сами — сверьте», запоминает снимок (seen_at) и закрывает задачи
-- «Реквизиты из статистики». Права — req_edit (владелец, главный бухгалтер, сопровождение) или администратор ESEP.
create or replace function public.stat_seen(p_company uuid) returns void
language plpgsql volatile security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Отметить сверку могут владелец, главный бухгалтер и сопровождение';
  end if;
  update public.companies c set stat_card = c.stat_card || jsonb_build_object('filled', '[]'::jsonb, 'seen_at', now())
   where c.id = p_company and c.stat_card is not null;
  perform private.stat_task_close(p_company);
end $function$;
revoke all on function public.stat_seen(uuid) from public, anon;
grant execute on function public.stat_seen(uuid) to authenticated, service_role;

-- 4. Исправление уже записанного (фирма 35c9d71f-… и любые другие): повторяемо
--   а) адрес, заполненный из статистики (filled содержит addr_legal и в «Реквизитах» ровно адрес из снимка) — убрать из «Реквизитов» и из filled;
update public.companies c
   set requisites = jsonb_set(c.requisites, '{f}', (c.requisites -> 'f') - 'addr_legal'),
       stat_card = jsonb_set(c.stat_card, '{filled}', coalesce((select jsonb_agg(x) from jsonb_array_elements_text(c.stat_card -> 'filled') x where x <> 'addr_legal'), '[]'::jsonb))
 where c.stat_card -> 'filled' ? 'addr_legal'
   and jsonb_typeof(c.requisites -> 'f') = 'object'
   and private.stat_norm(c.requisites -> 'f' ->> 'addr_legal') = private.stat_norm(c.stat_card ->> 'addr');
--   addr_legal в filled, но адрес уже поменяли руками — только убрать отметку
update public.companies c
   set stat_card = jsonb_set(c.stat_card, '{filled}', coalesce((select jsonb_agg(x) from jsonb_array_elements_text(c.stat_card -> 'filled') x where x <> 'addr_legal'), '[]'::jsonb))
 where c.stat_card -> 'filled' ? 'addr_legal';
--   б) руководитель, заполненный из статистики КАПСОМ, — в обычный регистр (и в снимке тоже)
update public.companies c
   set requisites = jsonb_set(c.requisites, '{f,dir_name}', to_jsonb(private.stat_person_case(c.requisites -> 'f' ->> 'dir_name')))
 where c.stat_card -> 'filled' ? 'dir_name'
   and jsonb_typeof(c.requisites -> 'f') = 'object'
   and coalesce(c.requisites -> 'f' ->> 'dir_name', '') <> ''
   and c.requisites -> 'f' ->> 'dir_name' is distinct from private.stat_person_case(c.requisites -> 'f' ->> 'dir_name');
update public.companies c
   set stat_card = jsonb_set(c.stat_card, '{director}', to_jsonb(private.stat_person_case(c.stat_card ->> 'director')))
 where coalesce(c.stat_card ->> 'director', '') <> ''
   and c.stat_card ->> 'director' is distinct from private.stat_person_case(c.stat_card ->> 'director');
