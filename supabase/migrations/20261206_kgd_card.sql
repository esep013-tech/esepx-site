-- 06.12.2026 Реквизиты фирмы и ККМ из кабинета налогоплательщика (карточка docs/tasks/2026-12-05-rekvizity-iz-knp.md).
-- Робот «Мониторинг КН» при каждой проверке КН (и по «↻ Обновить сейчас») открывает knp.kgd.gov.kz/profile, собирает разделы
-- скриптом ops/uipath/knp_profile.js и шлёт в robot-api {action:'requisites', robot:'kn_monitoring'}. Сервер раскладывает по полям
-- и вызывает kgd_card_save:
--   companies.kgd_card / kgd_card_at — снимок последнего чтения профиля КНП (отдельно от stat_card — снимки роботов не затирают друг друга);
--   пустое в «Реквизитах» заполняется само («заполнилось само — сверьте» + «Сверено»), заполненное — только через «⟳ Сверить с госпорталами»
--   → kgd_apply; «Сверено» → kgd_seen. Права — как у registry_apply / stat_apply: req_edit (владелец, главный бухгалтер, сопровождение)
--   или администратор ESEP.
--   Порядок источников (решение Жанны 05–06.12.2026): реестр юрлиц главнее для наименования, юр. адреса и руководителя ТОО; КНП — для
--   налогового (УГД, НДС, ОКЭД, ККМ, статус) и всех полей ИП; статистика — только КАТО/КРП/КФС/КСЭ/КОПФ и то, чего нет в КГД.
--   Изменилось в КНП по сравнению с прошлым снимком (первый снимок — без задач) — сразу задача владельцу, главному бухгалтеру и
--   сопровождению фирмы (без дублей): юридический адрес, код УГД по месту нахождения, статус из «Дополнительных сведений»,
--   постановка/снятие с НДС, список ККМ.
--   requisites.kkm — строка из 7: [Марка (модель), Рег. номер в КГД, Заводской номер, ОФД, Адрес установки, Дата постановки (гггг-мм-дд),
--   Год выпуска]; старые строки из 5 читаются как есть.
--   Банковские счета: только у ТОО и только открытые (банк + ИИК) — пункт сверки «добавить», ничего не удаляем; у ИП не берём.
--   Не хранится вообще (робот не читает, сервер выбрасывает): документ удостоверения личности, дата и место рождения, адреса физлица,
--   РКА, ИИН руководителя и учредителей, факс, почтовый индекс, строки истории.
-- Повторяемая: add column if not exists, create or replace.

alter table public.companies add column if not exists kgd_card jsonb;
alter table public.companies add column if not exists kgd_card_at timestamptz;
comment on column public.companies.kgd_card is 'Снимок профиля кабинета налогоплательщика (робот «Мониторинг КН», robot-api requisites): kind, bin, name, reg_date, addr_legal, director, oked [[код,название,процент]…], vat {payer,date,type}, ugd/ugd2 {code,name}, kkm [{reg_no,model,serial,year,reg_date,addr,ofd}], status [{name,value,from}], banks [{bank,bik,iik,cur}] (только ТОО), raw, filled, seen_at; e-mail и телефон — в private.firm_gov_contacts';

-- Контакты из профилей госсайтов (e-mail, телефон, контактное лицо) — не в снимках (их читает любой участник фирмы), а отдельно:
-- читать может только тот, кто меняет реквизиты (владелец, главный бухгалтер, сопровождение) или администратор ESEP — public.firm_gov_contacts.
create table if not exists private.firm_gov_contacts (
  company_id uuid primary key references public.companies(id) on delete cascade,
  knp jsonb,          -- {email, phone} из кабинета налогоплательщика
  stat jsonb,         -- {email, phone, contact} из кабинета статистики
  updated_at timestamptz not null default now()
);
revoke all on table private.firm_gov_contacts from public, anon, authenticated;

-- записать контакты источника ('knp' | 'stat'); пустое — не трогаем прежнее
create or replace function private.gov_contacts_put(p_company uuid, p_src text, p_val jsonb) returns void
language plpgsql security definer set search_path to '' as $function$
declare v jsonb := jsonb_strip_nulls(coalesce(p_val, '{}'::jsonb));
begin
  v := (select coalesce(jsonb_object_agg(k, x), '{}'::jsonb) from jsonb_each(v) e(k, x) where coalesce(trim(x #>> '{}'), '') <> '');
  if v = '{}'::jsonb or p_src not in ('knp', 'stat') then return; end if;
  insert into private.firm_gov_contacts(company_id, knp, stat) values (p_company, case when p_src = 'knp' then v end, case when p_src = 'stat' then v end)
  on conflict (company_id) do update set knp = case when p_src = 'knp' then v else private.firm_gov_contacts.knp end,
                                         stat = case when p_src = 'stat' then v else private.firm_gov_contacts.stat end, updated_at = now();
end $function$;
revoke all on function private.gov_contacts_put(uuid, text, jsonb) from public, anon, authenticated;

-- убрать контакты из raw снимка: пары [подпись, значение] (статистика) и [раздел, группа, подпись, значение] (КНП, raw.pairs)
create or replace function private.gov_raw_strip(p jsonb) returns jsonb
language sql immutable set search_path to '' as $function$
  select case
    when jsonb_typeof(p) = 'array' then coalesce((select jsonb_agg(e.x order by e.n) from jsonb_array_elements(p) with ordinality e(x, n)
      where not (jsonb_typeof(e.x) = 'array'
                 and coalesce(case when jsonb_array_length(e.x) >= 4 then e.x ->> 2 else e.x ->> 0 end, '') ~* '(почт|e-?mail|электронн|телефон|контактн|факс)')), '[]'::jsonb)
    when jsonb_typeof(p) = 'object' and p ? 'pairs' then jsonb_set(p, '{pairs}', private.gov_raw_strip(p -> 'pairs'))
    else p end;
$function$;
revoke all on function private.gov_raw_strip(jsonb) from public, anon, authenticated;

-- контакты фирмы из госсайтов — только req_edit или администратор ESEP; остальным null
create or replace function public.firm_gov_contacts(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then return null; end if;
  return (select jsonb_build_object('knp', c.knp, 'stat', c.stat, 'at', c.updated_at) from private.firm_gov_contacts c where c.company_id = p_company);
end $function$;
revoke all on function public.firm_gov_contacts(uuid) from public, anon;
grant execute on function public.firm_gov_contacts(uuid) to authenticated, service_role;

-- ККМ из снимка → строки «Реквизитов» [Марка, Рег. номер, Заводской, ОФД, Адрес, Дата постановки, Год выпуска]
create or replace function private.knp_kkm_rows(p_kkm jsonb) returns jsonb
language sql immutable set search_path to '' as $function$
  select coalesce(jsonb_agg(jsonb_build_array(
           left(coalesce(x.v ->> 'model', ''), 200), left(coalesce(x.v ->> 'reg_no', ''), 60), left(coalesce(x.v ->> 'serial', ''), 60),
           left(coalesce(x.v ->> 'ofd', ''), 200), left(coalesce(x.v ->> 'addr', ''), 400),
           case when coalesce(x.v ->> 'reg_date', '') ~ '^\d{4}-\d{2}-\d{2}$' then x.v ->> 'reg_date' else '' end,
           left(coalesce(x.v ->> 'year', ''), 10)) order by x.n), '[]'::jsonb)
    from jsonb_array_elements(case when jsonb_typeof(p_kkm) = 'array' then p_kkm else '[]'::jsonb end) with ordinality x(v, n)
   where jsonb_typeof(x.v) = 'object' and x.n <= 50;
$function$;
revoke all on function private.knp_kkm_rows(jsonb) from public, anon, authenticated;

-- набор ККМ по рег. номерам (для сравнения снимков): «A|B|C»; null — таблицы ККМ в снимке не было
create or replace function private.knp_kkm_key(p_kkm jsonb) returns text
language sql immutable set search_path to '' as $function$
  select case when jsonb_typeof(p_kkm) <> 'array' then null else
    coalesce((select string_agg(k, '|' order by k) from (
      select distinct upper(regexp_replace(coalesce(x.v ->> 'reg_no', ''), '\s', '', 'g')) k
        from jsonb_array_elements(p_kkm) x(v) where coalesce(x.v ->> 'reg_no', '') <> '') s), '') end;
$function$;
revoke all on function private.knp_kkm_key(jsonb) from public, anon, authenticated;

-- статусы налогоплательщика («Дополнительные сведения», только строки про статус) для сравнения: «название=значение|…»
create or replace function private.knp_status_key(p_status jsonb) returns text
language sql immutable set search_path to '' as $function$
  select case when jsonb_typeof(p_status) <> 'array' then null else
    coalesce((select string_agg(k, '|' order by k) from (
      select distinct lower(trim(coalesce(x.v ->> 'name', ''))) || '=' || lower(trim(coalesce(x.v ->> 'value', ''))) k
        from jsonb_array_elements(p_status) x(v) where coalesce(x.v ->> 'name', '') ~* 'статус') s), '') end;
$function$;
revoke all on function private.knp_status_key(jsonb) from public, anon, authenticated;

-- код УГД в «Реквизиты»: «5908 — УГД по району Тұран»
create or replace function private.knp_ugd_label(p jsonb) returns text
language sql immutable set search_path to '' as $function$
  select case when coalesce(p ->> 'code', '') ~ '^\d{4}$'
    then p ->> 'code' || case when coalesce(trim(p ->> 'name'), '') <> '' then ' — ' || left(trim(p ->> 'name'), 180) else '' end end;
$function$;
revoke all on function private.knp_ugd_label(jsonb) from public, anon, authenticated;

-- те же ли данные в снимке (без служебного и без e-mail/телефона) — для «Сверено» (seen_at)
create or replace function private.knp_same(p_prev jsonb, p_card jsonb) returns boolean
language sql immutable set search_path to '' as $function$
  select p_prev is not null and p_card is not null
     and (p_prev - 'raw' - 'at' - 'run_id' - 'source' - 'filled' - 'seen_at' - 'email' - 'phone')
       = (p_card - 'raw' - 'at' - 'run_id' - 'source' - 'filled' - 'seen_at' - 'email' - 'phone');
$function$;
revoke all on function private.knp_same(jsonb, jsonb) from public, anon, authenticated;

-- задача по изменению в КНП (по образцу stat_change_task): владельцу, главному бухгалтеру и сопровождению фирмы (нет их — администратору ESEP).
-- Без дублей: пока открыта задача с тем же видом и тем же новым значением — новую не ставим. Возвращает число новых задач.
create or replace function private.knp_task(p_company uuid, p_kind text, p_val text, p_title text, p_body text) returns integer
language plpgsql security definer set search_path to '' as $function$
declare c record; a record; kid uuid; n int := 0; k text := 'knp:' || p_company || ':' || p_kind || ':' || md5(coalesce(p_val, '')) || ':';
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
    values (left(p_title || ' · ' || c.name, 300), p_body, a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false,
            k || to_char(now() at time zone 'Asia/Almaty', 'YYYYMMDDHH24MISS') || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); n := n + 1; end if;
  end loop;
  return n;
end $function$;
revoke all on function private.knp_task(uuid, text, text, text, text) from public, anon, authenticated;

-- снимок от робота + автозаполнение пустого + задачи об изменениях. Только service_role (robot-api).
-- Возвращает {filled:[…], changes:[…], tasks:N}.
create or replace function public.kgd_card_save(p_company uuid, p_card jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; filled text[] := '{}'; changes text[] := '{}'; was jsonb; prev jsonb; reg jsonb; vp boolean;
  card jsonb; ul boolean; rm text; v text; tn int := 0; lnk text; dmy text; o text; nw text; kk jsonb;
begin
  if p_card is null or jsonb_typeof(p_card) <> 'object' then raise exception 'Нужен снимок (объект)'; end if;
  if length(p_card::text) > 60000 then raise exception 'Снимок больше 60 КБ'; end if;
  select coalesce(c.requisites, '{}'::jsonb), c.kgd_card -> 'filled', c.kgd_card, coalesce(c.registry, '{}'::jsonb), c.vat_payer
    into req, was, prev, reg, vp
    from public.companies c where c.id = p_company for update;
  if not found then raise exception 'Фирма не найдена'; end if;
  -- e-mail и телефон — не в снимок (его видят все участники фирмы), а в private.firm_gov_contacts
  perform private.gov_contacts_put(p_company, 'knp', jsonb_build_object('email', p_card ->> 'email', 'phone', p_card ->> 'phone'));
  card := p_card - 'filled' - 'seen_at' - 'email' - 'phone';
  if card ? 'raw' then card := jsonb_set(card, '{raw}', private.gov_raw_strip(card -> 'raw')); end if;
  -- ОКЭД — только 5-значные коды, без повторов (процент остаётся в снимке)
  ok := private.stat_oked_clean(card -> 'oked');
  ul := coalesce(card ->> 'kind', '') = 'UL';
  f := case when jsonb_typeof(req -> 'f') = 'object' then req -> 'f' else '{}'::jsonb end;

  -- ---- пустое в «Реквизитах» заполняется само ----
  if jsonb_array_length(ok) > 0 and private.stat_oked_empty(req -> 'oked') then
    -- у ТОО основной ОКЭД из реестра главнее: первая строка — из реестра, дальше коды КНП
    rm := case when ul and coalesce(reg ->> 'oked_code', '') ~ '^\d{5}$' then reg ->> 'oked_code' end;
    req := req || jsonb_build_object('oked', case when rm is null then ok
             else private.stat_oked_clean(jsonb_build_array(jsonb_build_array(rm, coalesce(reg ->> 'oked', ''))) || ok) end);
    filled := filled || 'oked'::text;
  end if;
  v := coalesce(card ->> 'reg_date', '');
  if v ~ '^\d{4}-\d{2}-\d{2}$' and coalesce(trim(f ->> 'reg_date'), '') = '' then f := f || jsonb_build_object('reg_date', v); filled := filled || 'reg_date'::text; end if;
  -- юр. адрес: у ТОО главнее реестр — из КНП, только если в реестре адреса нет
  v := trim(coalesce(card ->> 'addr_legal', ''));
  if v <> '' and coalesce(trim(f ->> 'addr_legal'), '') = '' and not (ul and coalesce(reg ->> 'addr', '') <> '') then
    f := f || jsonb_build_object('addr_legal', left(v, 500)); filled := filled || 'addr_legal'::text; end if;
  -- руководитель: у ИП — ФИО из КНП; у ТОО — только если реестр не дал
  v := private.stat_person_case(trim(coalesce(card ->> 'director', '')));
  if v <> '' and coalesce(trim(f ->> 'dir_name'), '') = '' and not (ul and coalesce(reg ->> 'director', '') <> '') then
    f := f || jsonb_build_object('dir_name', left(v, 300)); filled := filled || 'dir_name'::text; end if;
  -- коды УГД: по месту нахождения → kgd, по месту жительства (ИП) → kgd2
  v := private.knp_ugd_label(card -> 'ugd');
  if v is not null and coalesce(trim(f ->> 'kgd'), '') = '' then f := (f - 'kgd_src') || jsonb_build_object('kgd', v); filled := filled || 'kgd'::text; end if;
  v := private.knp_ugd_label(card -> 'ugd2');
  if v is not null and not ul and coalesce(trim(f ->> 'kgd2'), '') = '' then f := (f - 'kgd2_src') || jsonb_build_object('kgd2', v); filled := filled || 'kgd2'::text; end if;
  -- НДС: отметки в профиле фирмы ещё нет — ставим по КНП
  if vp is null and jsonb_typeof(card -> 'vat') = 'object' and jsonb_typeof(card -> 'vat' -> 'payer') = 'boolean' then
    vp := (card -> 'vat' ->> 'payer')::boolean; filled := filled || 'vat'::text;
    if vp and coalesce(card -> 'vat' ->> 'date', '') ~ '^\d{4}-\d{2}-\d{2}$' and coalesce(f ->> 'vat_date', '') = '' then f := f || jsonb_build_object('vat_date', card -> 'vat' ->> 'date'); end if;
  end if;
  -- ККМ: список в «Реквизитах» пуст — весь список из КНП
  kk := private.knp_kkm_rows(card -> 'kkm');
  if jsonb_array_length(kk) > 0 and not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(req -> 'kkm') = 'array' then req -> 'kkm' else '[]'::jsonb end) x(r)
                                                 where jsonb_typeof(x.r) = 'array' and exists (select 1 from jsonb_array_elements_text(x.r) y where trim(y) <> '')) then
    req := req || jsonb_build_object('kkm', kk); filled := filled || 'kkm'::text;
  end if;
  if cardinality(filled) > 0 then req := req || jsonb_build_object('f', f); end if;

  -- ---- изменилось в КНП по сравнению с прошлым снимком: сразу задача (первый снимок — без задач) ----
  if prev is not null then
    lnk := '[«Реквизиты»](#f-' || p_company || '/team)';
    -- юридический адрес / адрес регистрации
    o := trim(coalesce(prev ->> 'addr_legal', '')); nw := trim(coalesce(card ->> 'addr_legal', ''));
    -- отличие только в полном/коротком виде одного адреса (старые снимки хранили короткий) — не смена: сравниваем и короткие виды
    if nw <> '' and o <> '' and private.stat_norm(o) <> private.stat_norm(nw)
       and private.stat_norm(coalesce(nullif(prev ->> 'addr_short', ''), o)) <> private.stat_norm(coalesce(nullif(card ->> 'addr_short', ''), nw)) then
      changes := changes || 'addr_legal'::text;
      tn := tn + private.knp_task(p_company, 'addr', private.stat_norm(nw), 'В кабинете налогоплательщика сменился юридический адрес',
        'Робот «Мониторинг КН» увидел в профиле кабинета налогоплательщика новый адрес регистрации фирмы.' || E'\n'
        || 'Было: ' || o || E'\n' || 'Стало: ' || nw || E'\n'
        || 'Откройте ' || lnk || ' → «⟳ Сверить с госпорталами», отметьте пункт «Юридический адрес» и «Принять отмеченное»; затем внесите адрес в 1С и в договоры.');
    end if;
    -- код УГД по месту нахождения
    o := coalesce(prev -> 'ugd' ->> 'code', ''); nw := coalesce(card -> 'ugd' ->> 'code', '');
    if nw ~ '^\d{4}$' and o ~ '^\d{4}$' and o <> nw then
      changes := changes || 'kgd'::text;
      tn := tn + private.knp_task(p_company, 'ugd', nw, 'Фирма сменила УГД — платежи и отчёты теперь по коду ' || nw,
        'В кабинете налогоплательщика фирма теперь на учёте по месту нахождения в ' || private.knp_ugd_label(card -> 'ugd') || ' (было ' || coalesce(private.knp_ugd_label(prev -> 'ugd'), o) || ').' || E'\n'
        || 'Налоги платите и отчёты сдавайте по коду ' || nw || '. Код в ' || lnk || ' поменяйте через «⟳ Сверить с госпорталами» (пункт «Код УГД по месту нахождения») и проверьте его в 1С и в шаблонах платёжек.');
    end if;
    -- статус налогоплательщика («Дополнительные сведения»)
    o := private.knp_status_key(prev -> 'status'); nw := private.knp_status_key(card -> 'status');
    if o is not null and nw is not null and o <> nw then
      changes := changes || 'status'::text;
      v := (select string_agg(trim(x.v ->> 'value') || case when coalesce(x.v ->> 'from', '') ~ '^\d{4}-\d{2}-\d{2}$' then ' с ' || to_char((x.v ->> 'from')::date, 'DD.MM.YYYY') else '' end, '; ')
              from jsonb_array_elements(card -> 'status') x(v) where coalesce(x.v ->> 'name', '') ~* 'статус');
      tn := tn + private.knp_task(p_company, 'status', nw, 'В кабинете налогоплательщика изменился статус фирмы: ' || left(coalesce(v, 'нет статуса'), 120),
        'Робот «Мониторинг КН» увидел в профиле кабинета налогоплательщика («Дополнительные сведения») новый статус: ' || coalesce(v, 'нет статуса') || '.' || E'\n'
        || 'Проверьте, что это ожидаемо (приостановление, возобновление деятельности, ликвидация и т. п.). На странице фирмы ' || '[«Настройки фирмы»](#f-' || p_company || '/team)'
        || ' — подсказка: отметить или снять «Сдача отчётности приостановлена» одним нажатием (с отметкой сроки ФНО не показываются и повторяющиеся задачи не создаются). '
        || 'Роботы «Мониторинг КН» и «Статистика» работают всегда; остальные роботы при необходимости выключите у фирмы сами.');
    end if;
    -- постановка / снятие с учёта по НДС
    if jsonb_typeof(prev -> 'vat' -> 'payer') = 'boolean' and jsonb_typeof(card -> 'vat' -> 'payer') = 'boolean'
       and (prev -> 'vat' ->> 'payer') <> (card -> 'vat' ->> 'payer') then
      changes := changes || 'vat'::text;
      dmy := case when coalesce(card -> 'vat' ->> 'date', '') ~ '^\d{4}-\d{2}-\d{2}$' then ' с ' || to_char((card -> 'vat' ->> 'date')::date, 'DD.MM.YYYY') else '' end;
      tn := tn + private.knp_task(p_company, 'vat', card -> 'vat' ->> 'payer',
        case when (card -> 'vat' ->> 'payer')::boolean then 'Фирма поставлена на учёт по НДС' || dmy else 'Фирма снята с учёта по НДС' end,
        case when (card -> 'vat' ->> 'payer')::boolean
          then 'В кабинете налогоплательщика фирма теперь плательщик НДС' || dmy || '. Отметьте «Плательщик НДС» в профиле фирмы (или «⟳ Сверить с госпорталами» в ' || lnk || ', пункт «НДС»), проверьте учётную политику и ставку НДС в 1С и формы отчётности (300.00).'
          else 'В кабинете налогоплательщика у фирмы больше нет постановки на учёт по НДС. Снимите отметку «Плательщик НДС» (через «⟳ Сверить с госпорталами» в ' || lnk || ', пункт «НДС»), проверьте 1С и формы отчётности.' end);
    end if;
    -- список ККМ
    o := private.knp_kkm_key(prev -> 'kkm'); nw := private.knp_kkm_key(card -> 'kkm');
    if o is not null and nw is not null and o <> nw then
      changes := changes || 'kkm'::text;
      tn := tn + private.knp_task(p_company, 'kkm', nw, 'В кабинете налогоплательщика изменился список ККМ',
        'Робот «Мониторинг КН» увидел в профиле кабинета налогоплательщика другой список кассовых аппаратов: было ' || cardinality(string_to_array(nullif(o, ''), '|')) || ', стало ' || cardinality(string_to_array(nullif(nw, ''), '|')) || '.' || E'\n'
        || 'Сверьте ' || lnk || ': «⟳ Сверить с госпорталами» → пункт «Кассовые аппараты (ККМ)» → «Принять отмеченное»; проверьте ККМ в 1С и договор с ОФД.');
    end if;
  end if;

  update public.companies c
     set kgd_card = card
           -- «Сверено» остаётся в силе, пока данные те же
           || case when prev ? 'seen_at' and private.knp_same(prev, card) then jsonb_build_object('seen_at', prev -> 'seen_at') else '{}'::jsonb end
           || jsonb_build_object('filled',
           (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from (
              select jsonb_array_elements_text(case when jsonb_typeof(was) = 'array' then was else '[]'::jsonb end) x
              union select unnest(filled)) u)),
         kgd_card_at = now(),
         requisites = case when cardinality(filled) > 0 then req else c.requisites end,
         vat_payer = vp
   where c.id = p_company;
  return jsonb_build_object('filled', to_jsonb(filled), 'changes', to_jsonb(changes), 'tasks', tn);
end $function$;
revoke all on function public.kgd_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.kgd_card_save(uuid, jsonb) to service_role;

-- принять пункты КНП из «⟳ Сверить с госпорталами»: oked_list / oked_extra, reg_date, addr_legal, dir_name, kgd, kgd2,
-- vat_payer (+ vat_date), kkm (весь список строк по 7), bank_add ([[банк, БИК, ИИК, валюта]…] — только добавить, ничего не удаляем).
-- Права — req_edit (владелец, главный бухгалтер, сопровождение) или администратор ESEP. Возвращает requisites.
create or replace function public.kgd_apply(p_company uuid, p_fields jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; v text; k text; reg jsonb; first jsonb; kk jsonb; bk jsonb; b jsonb; iik text; vp boolean;
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Менять реквизиты могут владелец, главный бухгалтер и сопровождение';
  end if;
  if p_fields is null or jsonb_typeof(p_fields) <> 'object' then raise exception 'Нечего принимать'; end if;
  select coalesce(c.requisites, '{}'::jsonb), c.registry, c.vat_payer into req, reg, vp from public.companies c where c.id = p_company for update;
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
  foreach k in array array['reg_date', 'addr_legal', 'dir_name', 'kgd', 'kgd2'] loop
    if p_fields ? k then
      v := trim(coalesce(p_fields ->> k, ''));
      if v = '' then continue; end if;
      if k = 'reg_date' and v !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Дата регистрации — в виде гггг-мм-дд'; end if;
      if k in ('kgd', 'kgd2') and v !~ '^\d{4}' then raise exception 'Код УГД — 4 цифры в начале'; end if;
      f := f || jsonb_build_object(k, left(v, 500));
      if k in ('kgd', 'kgd2') then f := f - (k || '_src'); end if;   -- код из КНП: «⚠ Взято из ФНО…» больше не нужно
    end if;
  end loop;
  if p_fields ? 'vat_payer' and jsonb_typeof(p_fields -> 'vat_payer') = 'boolean' then
    vp := (p_fields ->> 'vat_payer')::boolean;
    if vp and coalesce(p_fields ->> 'vat_date', '') ~ '^\d{4}-\d{2}-\d{2}$' then f := f || jsonb_build_object('vat_date', p_fields ->> 'vat_date');
    elsif not vp then f := f - 'vat_date'; end if;
  end if;
  if p_fields ? 'kkm' then
    if jsonb_typeof(p_fields -> 'kkm') <> 'array' then raise exception 'ККМ — список строк'; end if;
    select coalesce(jsonb_agg((select jsonb_agg(left(coalesce(e.t, ''), 400) order by e.n) from jsonb_array_elements_text(x.r) with ordinality e(t, n) where e.n <= 7) order by x.n), '[]'::jsonb)
      into kk from jsonb_array_elements(p_fields -> 'kkm') with ordinality x(r, n) where jsonb_typeof(x.r) = 'array' and x.n <= 50;
    req := req || jsonb_build_object('kkm', kk);
  end if;
  if p_fields ? 'bank_add' and jsonb_typeof(p_fields -> 'bank_add') = 'array' then
    bk := case when jsonb_typeof(req -> 'banks') = 'array' then req -> 'banks' else '[]'::jsonb end;
    for b in select x from jsonb_array_elements(p_fields -> 'bank_add') x where jsonb_typeof(x) = 'array' loop
      iik := upper(regexp_replace(coalesce(b ->> 2, ''), '\s', '', 'g'));
      if iik !~ '^KZ[0-9A-Z]{18}$' then raise exception 'ИИК — 20 знаков, начинается с KZ'; end if;
      if exists (select 1 from jsonb_array_elements(bk) y where upper(regexp_replace(coalesce(y ->> 2, ''), '\s', '', 'g')) = iik) then continue; end if;
      -- [банк, БИК, ИИК, основной, в реквизитах, валюта]; первый счёт фирмы — основной
      bk := bk || jsonb_build_array(jsonb_build_array(left(coalesce(b ->> 0, ''), 200), left(upper(coalesce(b ->> 1, '')), 20), iik,
              case when jsonb_array_length(bk) = 0 then '1' else '' end, '1', left(upper(coalesce(b ->> 3, '')), 10)));
    end loop;
    req := req || jsonb_build_object('banks', bk);
  end if;
  req := req || jsonb_build_object('f', f);
  update public.companies c set requisites = req, vat_payer = vp,
         kgd_card = case when c.kgd_card is null then null else c.kgd_card || jsonb_build_object('filled', '[]'::jsonb, 'seen_at', now()) end
   where c.id = p_company;
  return req;
end $function$;
revoke all on function public.kgd_apply(uuid, jsonb) from public, anon;
grant execute on function public.kgd_apply(uuid, jsonb) to authenticated, service_role;

-- «Сверено»: проверил, принимать не нужно — снимает «заполнились сами — сверьте», запоминает снимок (seen_at): строка на «Главной»
-- и «⚠ … другие данные» не показываются, пока робот не принесёт другие данные. Права — req_edit или администратор ESEP.
create or replace function public.kgd_seen(p_company uuid) returns void
language plpgsql volatile security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Отметить сверку могут владелец, главный бухгалтер и сопровождение';
  end if;
  update public.companies c set kgd_card = c.kgd_card || jsonb_build_object('filled', '[]'::jsonb, 'seen_at', now())
   where c.id = p_company and c.kgd_card is not null;
end $function$;
revoke all on function public.kgd_seen(uuid) from public, anon;
grant execute on function public.kgd_seen(uuid) to authenticated, service_role;

-- Подсказка «В КНП: приостановлена — отметить «Сдача отчётности приостановлена»?» (решение Жанны 06.12.2026 12:04): одним нажатием ставит
-- или снимает отметку (reports_suspended, срок «до» — пусто). Молча не ставится — только по нажатию. Права — req_edit (владелец, главный
-- бухгалтер, сопровождение) или администратор ESEP; профиль фирмы целиком по-прежнему меняет только владелец.
create or replace function public.firm_susp_set(p_company uuid, p_on boolean) returns void
language plpgsql volatile security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Отметку могут ставить владелец, главный бухгалтер и сопровождение';
  end if;
  if p_on is null then raise exception 'Нужно да или нет'; end if;
  update public.companies set reports_suspended = p_on, reports_suspended_until = null where id = p_company and archived_at is null;
end $function$;
revoke all on function public.firm_susp_set(uuid, boolean) from public, anon;
grant execute on function public.firm_susp_set(uuid, boolean) to authenticated, service_role;

-- Проверка после применения (esep-test):
--   select private.knp_kkm_key('[{"reg_no":"b 2"},{"reg_no":"A1"}]'), private.knp_kkm_key('null');          -- 'A1|B2', null
--   select private.knp_ugd_label('{"code":"5908","name":"УГД по району Тұран"}');                           -- 5908 — УГД по району Тұран
--   select column_name from information_schema.columns where table_name = 'companies' and column_name like 'kgd_card%';
