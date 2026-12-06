-- Юридический адрес можно поправить вручную (решение Жанны 06.12.2026 18:31, карточка docs/tasks/2026-12-06-sverka-adres.md).
-- Кабинет пишет вместе с адресом requisites.f.addr_legal_manual — госадрес на момент правки (через firm_requisites_save, как остальные реквизиты);
-- пока госадрес тот же, сверка адрес не предлагает. Здесь: принят адрес сверкой (registry_apply — реестр/КГД, kgd_apply — КНП) — отметка снимается.
-- Роботы addr_legal не перезаписывают: kgd_card_save заполняет только пустой, stat_card_save адрес не берёт (20261205_stat_card_2.sql).
-- Тела функций — как были (registry_apply — как в базе, kgd_apply — из 20261206_kgd_card.sql), добавлена одна строка; права (GRANT) create or replace не меняет.

create or replace function public.registry_apply(p_company uuid, p_fields jsonb)
 returns void
 language plpgsql
 security definer
 set search_path to 'public', 'private'
as $function$
declare rq jsonb; f jsonb; ok jsonb; k text; v_vat boolean;
begin
  if not private.has_role(p_company, array['owner','chief_accountant','service']::member_role[]) then
    raise exception 'Принимать изменения реквизитов могут владелец, главный бухгалтер и сопровождение — у вас нет доступа';
  end if;
  if p_fields is null or jsonb_typeof(p_fields) <> 'object' then raise exception 'Изменения переданы в неверном виде'; end if;
  select coalesce(requisites, '{}'::jsonb) into rq from public.companies where id = p_company;
  f := coalesce(rq->'f', '{}'::jsonb);
  foreach k in array array['reg_date','addr_legal','dir_name','kgd'] loop
    if p_fields ? k and length(coalesce(p_fields->>k, '')) between 1 and 500 then
      f := f || jsonb_build_object(k, p_fields->>k);
      if k = 'addr_legal' then f := f - 'addr_legal_manual'; end if;   -- принят госадрес — отметки «введено вручную» больше нет
    end if;
  end loop;
  if p_fields ? 'oked_name' and length(coalesce(p_fields->>'oked_name', '')) between 1 and 500 then
    ok := case when jsonb_typeof(rq->'oked') = 'array' and jsonb_array_length(rq->'oked') > 0
      then jsonb_set(jsonb_set(rq->'oked', '{0,1}', to_jsonb(p_fields->>'oked_name')), '{0,0}', to_jsonb(coalesce(p_fields->>'oked_code', '')))
      else jsonb_build_array(jsonb_build_array(coalesce(p_fields->>'oked_code', ''), p_fields->>'oked_name')) end;
    rq := rq || jsonb_build_object('oked', ok);
  end if;
  if p_fields ? 'vat_payer' then
    v_vat := (p_fields->>'vat_payer')::boolean;
    if v_vat and (p_fields->>'vat_date') ~ '^\d{4}-\d{2}-\d{2}$' then f := f || jsonb_build_object('vat_date', p_fields->>'vat_date');
    elsif not v_vat then f := f - 'vat_date'; end if;
  end if;
  update public.companies set requisites = rq || jsonb_build_object('f', f),
    full_name = case when p_fields ? 'full_name' and length(coalesce(p_fields->>'full_name', '')) between 1 and 400 then p_fields->>'full_name' else full_name end,
    vat_payer = case when p_fields ? 'vat_payer' then v_vat else vat_payer end,
    tax_regime = case when p_fields->>'tax_regime' in ('general','simplified','retail','self_employed','farm','other') then p_fields->>'tax_regime' else tax_regime end
  where id = p_company;
end $function$;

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
      if k = 'addr_legal' then f := f - 'addr_legal_manual'; end if;   -- принят госадрес — отметки «введено вручную» больше нет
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
