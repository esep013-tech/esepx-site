-- КНП: ложный «плательщик НДС» (06.12.2026, карточка docs/tasks/2026-12-06-knp-nds-kkm.md).
-- До исправления robot-api/knp.ts раздел «НДС» со строкой «Тип постановки: -», «Дата постановки: » читался как {payer:true, date:null, type:"-"}.
-- 1) снимки с таким НДС → {payer:false} (без задач);
-- 2) kgd_card_save: не ставить задачу «Фирма снята с учёта по НДС», если прежний снимок — ложный «плательщик» (страховка);
-- «Плательщик НДС» в профиле фирмы (vat_payer) не трогаем — Жанна перепроверит сама (06.12.2026).
-- Повторяемая: create or replace, update только ложных снимков.

-- ложный «плательщик»: payer=true, дата пусто, тип пусто или «-» / «—»
create or replace function private.knp_vat_bogus(p_vat jsonb) returns boolean
language sql immutable set search_path to '' as $function$
  select jsonb_typeof(p_vat) = 'object' and p_vat ->> 'payer' = 'true'
     and coalesce(trim(p_vat ->> 'date'), '') = ''
     and coalesce(trim(p_vat ->> 'type'), '') ~ '^[-–—]*$';
$function$;
revoke all on function private.knp_vat_bogus(jsonb) from public, anon, authenticated;

-- 1) снимки
update public.companies c
   set kgd_card = c.kgd_card || jsonb_build_object('vat', jsonb_build_object('payer', false))
 where private.knp_vat_bogus(c.kgd_card -> 'vat');

-- 2) kgd_card_save
-- kgd_card_save — тело из 20261206_knp_banks_auto.sql; изменения 06.12.2026 (knp_vat_fix):
--   · ложный «плательщик» в присланном снимке (старый robot-api) записывается как {payer:false};
--   · задачи «снята с учёта по НДС» нет, если прежний снимок — ложный «плательщик» (дата пусто, тип пусто или «-»)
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
  -- ложный «плательщик» от старой версии robot-api (тип «-», дата пусто) — «не плательщик»
  if private.knp_vat_bogus(card -> 'vat') then card := jsonb_set(card, '{vat}', '{"payer": false}'::jsonb); end if;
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
       and (prev -> 'vat' ->> 'payer') <> (card -> 'vat' ->> 'payer')
       and not private.knp_vat_bogus(prev -> 'vat') then   -- ложный «плательщик» (тип «-») → «не плательщик»: не снятие с учёта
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

