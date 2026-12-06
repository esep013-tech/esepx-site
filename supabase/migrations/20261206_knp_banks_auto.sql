-- 06.12.2026 Открытые банковские счета ТОО из кабинета налогоплательщика добавляются в «Реквизиты» → «Банковские счета» сами
-- (карточка docs/tasks/2026-12-06-kartochka-firmy.md, ответ Жанны 06.12.2026 13:55 на вопрос 4; правило 13:51 «что можем заполнить — заполняем сами»).
-- Было: пункт сверки «Банковский счёт — добавить» и кнопка «добавить» в карточке. Стало: kgd_card_save при каждом снимке робота «Мониторинг КН»
-- дописывает в requisites.banks открытые счета, которых там нет (сравнение по ИИК без пробелов, в любом месте строки — старые строки
-- бывали в другом порядке); ничего не удаляет и не меняет; у ИП счета не берём (робот их и не приносит). Первый счёт пустого списка — основной.
-- БИК: из снимка (robot-api ставит по справочнику supabase/functions/_shared/bank_kz.ts); пусто — private.bank_kz_bik (тот же справочник;
-- копия здесь, как в 20261206_knp_bik.sql — меняется вместе с bank_kz.ts).
-- Разово: снимки, записанные раньше, — тем же правилом (повторный запуск ничего не меняет).
-- Повторяемая: create or replace.

-- БИК по ИИК: код банка — 5–7-й знаки IBAN KZ; нет в справочнике — ''
create or replace function private.bank_kz_bik(p_iik text) returns text
language sql immutable set search_path to '' as $function$
  select coalesce((select x.bik from (values
    ('722', 'CASPKZKA'), ('601', 'HSBKKZKX'), ('856', 'KCJBKZKX'), ('965', 'IRTYKZKA'), ('998', 'TSESKZKA'), ('948', 'EURIKZKA'),
    ('551', 'KSNVKZKA'), ('821', 'KINCKZKA'), ('849', 'NURSKZKX'), ('914', 'BRKEKZKA'), ('949', 'ATYNKZKA'), ('886', 'INLMKZKA'),
    ('913', 'BKCHKZKA'), ('832', 'CITIKZKA'), ('432', 'VTBAKZKZ'), ('070', 'KKMFKZ2A')) x(code, bik)
    where x.code = substr(upper(regexp_replace(coalesce(p_iik, ''), '\s', '', 'g')), 5, 3)), '');
$function$;
revoke all on function private.bank_kz_bik(text) from public, anon, authenticated;

-- requisites.banks + открытые счета снимка КНП (card.banks [{bank,bik,iik,cur,type?}]) → новый список: [банк, БИК, ИИК, основной, в реквизитах, валюта(, 'dep')];
-- 7-й элемент 'dep' — депозитный счёт, если в КНП есть признак типа (type/kind со словом «депозит»/«сберегат»; решение Жанны 06.12.2026 14:21), иначе не пишется;
-- счёт с тем же ИИК уже есть — пропускаем; ИИК не KZ + 18 знаков — пропускаем; не больше 30 счетов из снимка
create or replace function private.knp_banks_merge(p_banks jsonb, p_card_banks jsonb) returns jsonb
language plpgsql immutable set search_path to '' as $function$
declare bk jsonb := case when jsonb_typeof(p_banks) = 'array' then p_banks else '[]'::jsonb end; b jsonb; iik text; n int := 0;
begin
  if jsonb_typeof(p_card_banks) <> 'array' then return bk; end if;
  for b in select x from jsonb_array_elements(p_card_banks) x where jsonb_typeof(x) = 'object' loop
    n := n + 1; exit when n > 30;
    iik := upper(regexp_replace(coalesce(b ->> 'iik', ''), '\s', '', 'g'));
    continue when iik !~ '^KZ[0-9A-Z]{18}$';
    continue when exists (select 1 from jsonb_array_elements(bk) y cross join lateral jsonb_array_elements_text(case when jsonb_typeof(y) = 'array' then y else '[]'::jsonb end) t(s)
                           where upper(regexp_replace(t.s, '\s', '', 'g')) = iik);
    bk := bk || jsonb_build_array(jsonb_build_array(
            left(coalesce(b ->> 'bank', ''), 200),
            left(upper(coalesce(nullif(regexp_replace(coalesce(b ->> 'bik', ''), '\s', '', 'g'), ''), private.bank_kz_bik(iik))), 20),
            iik,
            case when jsonb_array_length(bk) = 0 then '1' else '' end,
            '1',
            left(upper(coalesce(b ->> 'cur', '')), 10))
            || case when concat_ws(' ', b ->> 'type', b ->> 'kind') ~* '(депозит|сберегат)' then '["dep"]'::jsonb else '[]'::jsonb end);
  end loop;
  return bk;
end $function$;
revoke all on function private.knp_banks_merge(jsonb, jsonb) from public, anon, authenticated;

-- счёт из «Реквизитов», которого нет среди открытых счетов снимка КНП, — по умолчанию «не в реквизитах» ([4] = ''), чтобы «Скопировать реквизиты»,
-- столбец «Реквизитов» и договоры вели его одинаково (решение Жанны 06.12.2026 14:21, замечание контролёра). Включили вручную — [4] = '2', не трогаем.
-- Список КНП пуст (таблицу могли не разобрать) — ничего не меняем. Строки без ИИК и короче 5 элементов не трогаем.
create or replace function private.knp_banks_closed(p_banks jsonb, p_card_banks jsonb) returns jsonb
language sql immutable set search_path to '' as $function$
  select case when jsonb_typeof(p_banks) <> 'array' or jsonb_typeof(p_card_banks) <> 'array'
              or not exists (select 1 from jsonb_array_elements(p_card_banks) b where coalesce(b ->> 'iik', '') <> '') then p_banks
    else (select coalesce(jsonb_agg(case
            when jsonb_typeof(x.r) = 'array' and jsonb_array_length(x.r) >= 5 and coalesce(x.r ->> 4, '') not in ('', '2')
             and exists (select 1 from jsonb_array_elements_text(x.r) t(s) where upper(regexp_replace(t.s, '\s', '', 'g')) ~ '^KZ[0-9A-Z]{18}$')
             and not exists (select 1 from jsonb_array_elements(p_card_banks) b cross join lateral jsonb_array_elements_text(x.r) t(s)
                              where coalesce(b ->> 'iik', '') <> '' and upper(regexp_replace(t.s, '\s', '', 'g')) = upper(regexp_replace(b ->> 'iik', '\s', '', 'g')))
            then jsonb_set(x.r, '{4}', '""'::jsonb) else x.r end order by x.n), '[]'::jsonb)
          from jsonb_array_elements(p_banks) with ordinality x(r, n)) end;
$function$;
revoke all on function private.knp_banks_closed(jsonb, jsonb) from public, anon, authenticated;

-- снимок от робота + автозаполнение пустого + открытые счета ТОО + задачи об изменениях (остальное — как в 20261206_kgd_card.sql)
create or replace function public.kgd_card_save(p_company uuid, p_card jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; filled text[] := '{}'; changes text[] := '{}'; was jsonb; prev jsonb; reg jsonb; vp boolean;
  card jsonb; ul boolean; rm text; v text; tn int := 0; lnk text; dmy text; o text; nw text; kk jsonb; bk jsonb; bchg boolean := false;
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
  -- открытые счета ТОО из КНП — в «Банковские счета» сами, без «добавить» (ответ Жанны 06.12.2026 13:55, вопрос 4):
  -- только новые ИИК, ничего не удаляем и не меняем; БИК — из снимка (robot-api ставит по _shared/bank_kz.ts), пусто — private.bank_kz_bik
  if ul then
    bk := private.knp_banks_merge(req -> 'banks', card -> 'banks');
    if jsonb_array_length(bk) > jsonb_array_length(case when jsonb_typeof(req -> 'banks') = 'array' then req -> 'banks' else '[]'::jsonb end) then
      req := req || jsonb_build_object('banks', bk); filled := filled || 'banks'::text;
    end if;
    -- счёт, которого нет среди открытых в КНП, — по умолчанию не в реквизитах
    bk := private.knp_banks_closed(req -> 'banks', card -> 'banks');
    if bk is distinct from req -> 'banks' then req := req || jsonb_build_object('banks', bk); bchg := true; end if;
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
         requisites = case when cardinality(filled) > 0 or bchg then req else c.requisites end,
         vat_payer = vp
   where c.id = p_company;
  return jsonb_build_object('filled', to_jsonb(filled), 'changes', to_jsonb(changes), 'tasks', tn);
end $function$;
revoke all on function public.kgd_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.kgd_card_save(uuid, jsonb) to service_role;

-- разово: открытые счета из уже записанных снимков КНП (только ТОО) — с отметкой «banks» в kgd_card.filled, чтобы в карточке было видно
-- «Роботы заполнили пустое: банковские счета — сверьте» (не молча); повторный запуск ничего не меняет
update public.companies c
   set requisites = coalesce(c.requisites, '{}'::jsonb) || jsonb_build_object('banks', private.knp_banks_merge(c.requisites -> 'banks', c.kgd_card -> 'banks')),
       kgd_card = jsonb_set(c.kgd_card, '{filled}', (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from (
                    select jsonb_array_elements_text(case when jsonb_typeof(c.kgd_card -> 'filled') = 'array' then c.kgd_card -> 'filled' else '[]'::jsonb end) x
                    union select 'banks') u))
 where coalesce(c.kgd_card ->> 'kind', '') = 'UL'
   and jsonb_typeof(c.kgd_card -> 'banks') = 'array'
   and jsonb_array_length(private.knp_banks_merge(c.requisites -> 'banks', c.kgd_card -> 'banks'))
       > jsonb_array_length(case when jsonb_typeof(c.requisites -> 'banks') = 'array' then c.requisites -> 'banks' else '[]'::jsonb end);

-- разово: счета, которых нет среди открытых в уже записанных снимках КНП, — «не в реквизитах» (повторный запуск ничего не меняет)
update public.companies c
   set requisites = c.requisites || jsonb_build_object('banks', private.knp_banks_closed(c.requisites -> 'banks', c.kgd_card -> 'banks'))
 where coalesce(c.kgd_card ->> 'kind', '') = 'UL'
   and jsonb_typeof(c.requisites -> 'banks') = 'array'
   and private.knp_banks_closed(c.requisites -> 'banks', c.kgd_card -> 'banks') is distinct from c.requisites -> 'banks';
