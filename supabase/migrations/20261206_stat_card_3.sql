-- 06.12.2026 Статистика — только то, чего нет в КГД (дополнение Жанны 06.12.2026 11:49, карточка docs/tasks/2026-12-05-rekvizity-iz-knp.md).
-- Каждое значение на карточке фирмы — один раз, из главного источника (реестр юрлиц / кабинет налогоплательщика > статистика).
--  1. Основной ОКЭД из статистики не берём и не предлагаем вообще (только КГД/реестр). Дополнительные ОКЭД из статистики — только у фирм
--     с основным ОКЭД из реестра и только пока нет ОКЭД из кабинета налогоплательщика (companies.kgd_card.oked).
--  2. Дата регистрации и руководитель из статистики — только если их не дали ни реестр, ни кабинет налогоплательщика.
--  3. Телефон, e-mail и контактное лицо — не в снимке (его читают все участники фирмы), а в private.firm_gov_contacts (читает только req_edit
--     через public.firm_gov_contacts); уже записанное переносится, из снимков и raw убирается (замечание контролёра 06.12.2026).
--  Остальное в снимке stat_card — как есть. Повторяемая: create or replace; перенос — по условию, второй прогон ничего не меняет.
--  Нужна 20261206_kgd_card.sql (колонка kgd_card, private.firm_gov_contacts, gov_contacts_put, gov_raw_strip).

-- что из снимка статистики отличается от «Реквизитов»; p_reg — данные главных источников (реестр + КНП, см. private.stat_main_src)
create or replace function private.stat_diff_keys(p_req jsonb, p_reg jsonb, p_card jsonb) returns text[]
language plpgsql immutable set search_path to '' as $function$
declare out text[] := '{}'; f jsonb; sc text[]; qc text[]; rm text;
begin
  f := case when jsonb_typeof(p_req -> 'f') = 'object' then p_req -> 'f' else '{}'::jsonb end;
  select coalesce(array_agg(x.v ->> 0 order by x.n), '{}') into sc from jsonb_array_elements(private.stat_oked_clean(p_card -> 'oked')) with ordinality x(v, n);
  select coalesce(array_agg(x.v ->> 0 order by x.n), '{}') into qc from jsonb_array_elements(private.stat_oked_clean(p_req -> 'oked')) with ordinality x(v, n);
  rm := case when coalesce(p_reg ->> 'kind', '') <> 'IP' and coalesce(p_reg ->> 'oked_code', '') ~ '^\d{5}$' then p_reg ->> 'oked_code' end;
  -- только дополнительные ОКЭД, только при основном из реестра и без ОКЭД из КНП
  if cardinality(sc) > 0 and rm is not null and not coalesce((p_reg ->> 'knp_oked')::boolean, false) then
    if array(select unnest(sc) except select rm order by 1) is distinct from array(select unnest(qc[2:]) except select rm order by 1) then out := out || 'oked'::text; end if;
  end if;
  if coalesce(p_reg ->> 'reg_date', '') = '' and coalesce(p_card ->> 'reg_date', '') ~ '^\d{4}-\d{2}-\d{2}$'
     and coalesce(f ->> 'reg_date', '') <> p_card ->> 'reg_date' then out := out || 'reg_date'::text; end if;
  if coalesce(p_reg ->> 'director', '') = '' and private.stat_norm(p_card ->> 'director') <> ''
     and private.stat_norm(f ->> 'dir_name') <> private.stat_norm(p_card ->> 'director') then out := out || 'dir_name'::text; end if;
  return out;
end $function$;
revoke all on function private.stat_diff_keys(jsonb, jsonb, jsonb) from public, anon, authenticated;

-- главные источники для статистики: реестр (companies.registry) + то, что дал кабинет налогоплательщика (kgd_card)
create or replace function private.stat_main_src(p_reg jsonb, p_kgd jsonb) returns jsonb
language sql immutable set search_path to '' as $function$
  select coalesce(p_reg, '{}'::jsonb)
    || jsonb_strip_nulls(jsonb_build_object(
         'reg_date', coalesce(nullif(p_reg ->> 'reg_date', ''), nullif(p_kgd ->> 'reg_date', '')),
         'director', coalesce(nullif(p_reg ->> 'director', ''), nullif(p_kgd ->> 'director', '')),
         'knp_oked', case when jsonb_typeof(p_kgd -> 'oked') = 'array' and jsonb_array_length(p_kgd -> 'oked') > 0 then true end));
$function$;
revoke all on function private.stat_main_src(jsonb, jsonb) from public, anon, authenticated;

-- снимок от робота «Статистика» + автозаполнение пустого с самым низким приоритетом (см. шапку)
create or replace function public.stat_card_save(p_company uuid, p_card jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; filled text[] := '{}'; was jsonb; prev jsonb; reg jsonb; k text; src text; rm text; diff text[]; tn int := 0;
begin
  if p_card is null or jsonb_typeof(p_card) <> 'object' then raise exception 'Нужен снимок (объект)'; end if;
  if length(p_card::text) > 60000 then raise exception 'Снимок больше 60 КБ'; end if;
  -- контакты — в private.firm_gov_contacts, не в снимок
  perform private.gov_contacts_put(p_company, 'stat', jsonb_build_object('email', p_card ->> 'email', 'phone', p_card ->> 'phone', 'contact', p_card ->> 'contact'));
  p_card := p_card - 'email' - 'phone' - 'contact';
  if p_card ? 'raw' then p_card := jsonb_set(p_card, '{raw}', private.gov_raw_strip(p_card -> 'raw')); end if;
  select coalesce(c.requisites, '{}'::jsonb), c.stat_card -> 'filled', c.stat_card, private.stat_main_src(c.registry, c.kgd_card) into req, was, prev, reg
    from public.companies c where c.id = p_company for update;
  if not found then raise exception 'Фирма не найдена'; end if;
  f := case when jsonb_typeof(req -> 'f') = 'object' then req -> 'f' else '{}'::jsonb end;
  ok := private.stat_oked_clean(p_card -> 'oked');
  -- ОКЭД пуст: только у ТОО с основным ОКЭД из реестра и без ОКЭД из КНП — основной из реестра, дальше дополнительные из статистики
  rm := case when coalesce(reg ->> 'kind', '') <> 'IP' and coalesce(reg ->> 'oked_code', '') ~ '^\d{5}$' then reg ->> 'oked_code' end;
  if jsonb_array_length(ok) > 0 and rm is not null and not coalesce((reg ->> 'knp_oked')::boolean, false) and private.stat_oked_empty(req -> 'oked') then
    req := req || jsonb_build_object('oked', private.stat_oked_clean(jsonb_build_array(jsonb_build_array(rm, coalesce(reg ->> 'oked', ''))) || ok));
    filled := filled || 'oked'::text;
  end if;
  -- дата регистрации и руководитель — только если их нет ни в реестре, ни в КНП; адрес не берём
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
           || case when private.stat_same(prev, p_card || jsonb_build_object('oked', ok)) and prev ? 'seen_at' then jsonb_build_object('seen_at', prev -> 'seen_at') else '{}'::jsonb end
           || jsonb_build_object('oked', ok, 'filled',
           (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from (
              select jsonb_array_elements_text(case when jsonb_typeof(was) = 'array' then was else '[]'::jsonb end) x
              union select unnest(filled)) u)),
         stat_card_at = now(),
         requisites = case when cardinality(filled) > 0 then req else c.requisites end
   where c.id = p_company;
  diff := private.stat_diff_keys(req, reg, p_card || jsonb_build_object('oked', ok));
  if cardinality(filled) > 0
     or (cardinality(diff) > 0 and not private.stat_same(prev, p_card || jsonb_build_object('oked', ok))) then
    tn := private.stat_change_task(p_company, array(select distinct x from unnest(filled || diff) x order by 1));
  end if;
  return jsonb_build_object('filled', to_jsonb(filled), 'diff', to_jsonb(diff), 'tasks', tn);
end $function$;
revoke all on function public.stat_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.stat_card_save(uuid, jsonb) to service_role;

-- 3. Перенос уже записанных контактов из снимков в private.firm_gov_contacts и чистка снимков (повторяемо)
select private.gov_contacts_put(c.id, 'stat', jsonb_build_object('email', c.stat_card ->> 'email', 'phone', c.stat_card ->> 'phone', 'contact', c.stat_card ->> 'contact'))
  from public.companies c where c.stat_card ?| array['email', 'phone', 'contact'];
update public.companies c
   set stat_card = (c.stat_card - 'email' - 'phone' - 'contact')
         || case when c.stat_card ? 'raw' then jsonb_build_object('raw', private.gov_raw_strip(c.stat_card -> 'raw')) else '{}'::jsonb end
 where c.stat_card ?| array['email', 'phone', 'contact'] or private.gov_raw_strip(c.stat_card -> 'raw') is distinct from c.stat_card -> 'raw';
select private.gov_contacts_put(c.id, 'knp', jsonb_build_object('email', c.kgd_card ->> 'email', 'phone', c.kgd_card ->> 'phone'))
  from public.companies c where c.kgd_card ?| array['email', 'phone'];
update public.companies c
   set kgd_card = (c.kgd_card - 'email' - 'phone')
         || case when c.kgd_card ? 'raw' then jsonb_build_object('raw', private.gov_raw_strip(c.kgd_card -> 'raw')) else '{}'::jsonb end
 where c.kgd_card ?| array['email', 'phone'] or private.gov_raw_strip(c.kgd_card -> 'raw') is distinct from c.kgd_card -> 'raw';
