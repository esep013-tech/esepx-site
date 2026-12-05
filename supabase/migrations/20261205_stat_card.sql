-- 05.12.2026 Реквизиты фирмы из кабинета статистики (карточка docs/tasks/2026-12-05-rekvizity-iz-statistiki.md).
-- Робот «Статистика» читает «Мой профиль» в кабинете респондента stat.gov.kz и шлёт в robot-api {action:'requisites'}.
-- Сервер раскладывает подписи по полям и вызывает stat_card_save:
--   companies.stat_card / stat_card_at — снимок последнего чтения профиля (как registry / registry_at), только чтение в кабинете;
--   пустое в «Реквизитах» (ОКЭД, дата регистрации, юридический адрес, руководитель) заполняется само (решение Жанны 05.12.2026, ответ 2б);
--   заполненное и отличающееся — только через «⟳ Сверить с госпорталами» → галочка → stat_apply (права как у registry_apply:
--   req_edit — владелец, главный бухгалтер, сопровождение; или администратор ESEP).
-- registry_apply не трогаем: пункты статистики принимает отдельная stat_apply (логика сверки с КГД/реестром прежняя).
-- Телефон и e-mail из профиля хранятся в снимке, помощнику ИИ не передаются (assistant context() их не читает).
-- Повторяемая: add column if not exists, create or replace.

alter table public.companies add column if not exists stat_card jsonb;
alter table public.companies add column if not exists stat_card_at timestamptz;
comment on column public.companies.stat_card is 'Снимок «Мой профиль» кабинета статистики (робот «Статистика», robot-api requisites): oked [[код,название]…], kato, krp, kfs, kse, kopf, addr, director, reg_date, phone, email, raw';

-- ОКЭД в «Реквизитах» пуст: нет ни одной строки с кодом или названием
create or replace function private.stat_oked_empty(p_oked jsonb) returns boolean
language sql immutable set search_path to '' as $function$
  select not exists (
    select 1 from jsonb_array_elements(case when jsonb_typeof(p_oked) = 'array' then p_oked else '[]'::jsonb end) x(v)
     where jsonb_typeof(x.v) = 'array' and (coalesce(trim(x.v ->> 0), '') <> '' or coalesce(trim(x.v ->> 1), '') <> ''));
$function$;
revoke all on function private.stat_oked_empty(jsonb) from public, anon, authenticated;

-- список ОКЭД [[код, название], …] из присланного: только 5-значные коды, без повторов, не больше 60
create or replace function private.stat_oked_clean(p_oked jsonb) returns jsonb
language sql immutable set search_path to '' as $function$
  select coalesce(jsonb_agg(jsonb_build_array(s.code, s.name) order by s.n), '[]'::jsonb)
    from (
      select distinct on (t.code) t.code, t.name, t.n
        from (
          select regexp_replace(coalesce(x.v ->> 0, ''), '\D', '', 'g') as code, left(trim(coalesce(x.v ->> 1, '')), 300) as name, x.n
            from jsonb_array_elements(case when jsonb_typeof(p_oked) = 'array' then p_oked else '[]'::jsonb end) with ordinality x(v, n)
           where jsonb_typeof(x.v) = 'array'
        ) t
       where t.code ~ '^\d{5}$'
       order by t.code, t.n
    ) s
   where s.n <= 60;
$function$;
revoke all on function private.stat_oked_clean(jsonb) from public, anon, authenticated;

-- снимок от робота + автозаполнение пустых полей «Реквизитов». Только service_role (robot-api).
-- Возвращает {filled:[ключи, которые заполнились сами]}. В снимке filled копится (прежние + новые), пока не сверят: сбрасывает stat_apply.
create or replace function public.stat_card_save(p_company uuid, p_card jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; filled text[] := '{}'; was jsonb; k text; src text;
begin
  if p_card is null or jsonb_typeof(p_card) <> 'object' then raise exception 'Нужен снимок (объект)'; end if;
  if length(p_card::text) > 60000 then raise exception 'Снимок больше 60 КБ'; end if;
  select coalesce(c.requisites, '{}'::jsonb), c.stat_card -> 'filled' into req, was from public.companies c where c.id = p_company for update;
  if not found then raise exception 'Фирма не найдена'; end if;
  f := case when jsonb_typeof(req -> 'f') = 'object' then req -> 'f' else '{}'::jsonb end;
  ok := private.stat_oked_clean(p_card -> 'oked');
  if jsonb_array_length(ok) > 0 and private.stat_oked_empty(req -> 'oked') then
    req := req || jsonb_build_object('oked', ok); filled := filled || 'oked'::text;
  end if;
  -- ключ «Реквизитов» ← ключ снимка
  foreach k in array array['reg_date', 'addr_legal', 'dir_name'] loop
    src := trim(coalesce(p_card ->> (case k when 'addr_legal' then 'addr' when 'dir_name' then 'director' else k end), ''));
    if k = 'reg_date' and src !~ '^\d{4}-\d{2}-\d{2}$' then src := ''; end if;
    if src <> '' and coalesce(trim(f ->> k), '') = '' then
      f := f || jsonb_build_object(k, left(src, 500)); filled := filled || k;
    end if;
  end loop;
  if cardinality(filled) > 0 then req := req || jsonb_build_object('f', f); end if;
  update public.companies c
     set stat_card = (p_card - 'oked' - 'filled') || jsonb_build_object('oked', ok, 'filled',
           (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from (
              select jsonb_array_elements_text(case when jsonb_typeof(was) = 'array' then was else '[]'::jsonb end) x
              union select unnest(filled)) u)),
         stat_card_at = now(),
         requisites = case when cardinality(filled) > 0 then req else c.requisites end
   where c.id = p_company;
  return jsonb_build_object('filled', to_jsonb(filled));
end $function$;
revoke all on function public.stat_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.stat_card_save(uuid, jsonb) to service_role;

-- принять пункты статистики из «⟳ Сверить с госпорталами»: oked_list (весь список, первый — основной) или oked_extra (только
-- дополнительные: основной остаётся из «Реквизитов», а если там пусто — из госреестра companies.registry), reg_date, addr_legal, dir_name.
-- После принятия отметка «заполнились сами — сверьте» (stat_card.filled) снимается.
-- Права — как у registry_apply: req_edit (владелец, главный бухгалтер, сопровождение) или администратор ESEP. Возвращает requisites.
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
  foreach k in array array['reg_date', 'addr_legal', 'dir_name'] loop
    if p_fields ? k then
      v := trim(coalesce(p_fields ->> k, ''));
      if v = '' then continue; end if;
      if k = 'reg_date' and v !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Дата регистрации — в виде гггг-мм-дд'; end if;
      f := f || jsonb_build_object(k, left(v, 500));
    end if;
  end loop;
  req := req || jsonb_build_object('f', f);
  update public.companies c set requisites = req,
         stat_card = case when c.stat_card is null then null else c.stat_card || jsonb_build_object('filled', '[]'::jsonb) end
   where c.id = p_company;
  return req;
end $function$;
revoke all on function public.stat_apply(uuid, jsonb) from public, anon;
grant execute on function public.stat_apply(uuid, jsonb) to authenticated, service_role;

-- «Сверено»: снять отметку «заполнились сами — сверьте» (stat_card.filled). Кабинет зовёт после сохранения «Реквизитов» и по кнопке
-- «Сверено» рядом с надписью. Права — req_edit (владелец, главный бухгалтер, сопровождение) или администратор ESEP.
create or replace function public.stat_seen(p_company uuid) returns void
language plpgsql volatile security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Отметить сверку могут владелец, главный бухгалтер и сопровождение';
  end if;
  update public.companies c set stat_card = c.stat_card || jsonb_build_object('filled', '[]'::jsonb)
   where c.id = p_company and c.stat_card is not null and jsonb_array_length(coalesce(c.stat_card -> 'filled', '[]'::jsonb)) > 0;
end $function$;
revoke all on function public.stat_seen(uuid) from public, anon;
grant execute on function public.stat_seen(uuid) to authenticated, service_role;

-- Проверка после применения (esep-test):
--   select private.stat_oked_clean('[["47.19.0","Прочая розничная"],["47190","дубль"],["abc","x"],["62010",""]]');  -- [["47190","Прочая розничная"],["62010",""]]
--   select private.stat_oked_empty('[["",""]]'), private.stat_oked_empty('[["47190",""]]');                         -- true, false
--   select column_name from information_schema.columns where table_name = 'companies' and column_name like 'stat_card%';
