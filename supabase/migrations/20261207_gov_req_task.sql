-- «Реквизиты от роботов»: одна задача на фирму, решение прямо в задаче (карточка docs/tasks/2026-12-07-rekvizity-v-zadache.md).
-- Ответы Жанны 07.12.2026: важные изменения КНП (адрес, УГД, НДС, ККМ) — строкой «Важно: …» в этой же задаче, статус — отдельной задачей (как было);
-- при первой выкладке задачи по уже накопленным несверенным отличиям — только администратору ESEP, клиентам — со следующих снимков;
-- сверки с госреестром по расписанию нет.
-- Идемпотентно: create or replace; разовая раздача администратору — только по фирмам без открытой задачи «Реквизиты от роботов».
-- Нужны: 20261205_stat_card_2.sql, 20261206_stat_card_3.sql, 20261206_kgd_card.sql, 20261206_knp_banks_auto.sql, 20261206_knp_vat_fix.sql.

-- ===== 1. Что из снимка КНП отличается от «Реквизитов» (ключи) =====
-- Те же правила, что knpDiff в cabinet/index.html (окно «⟳ Сверить с госпорталами» и «Требует решения»): МЕНЯЕШЬ ОДНО — ПОПРАВЬ ДРУГОЕ.
-- Нужен только для «ставить ли задачу» и числа N в её названии; список пунктов в задаче рисует кабинет (knpDiff).
-- p_reg — companies.registry (последняя сверка), p_vat — companies.vat_payer, p_ip — фирма ИП (в кабинете binLbl/govIP: вид из КНП, потом из реестра).

-- марка ККМ без версии программы — как kkmModel в кабинете и в robot-api/knp.ts
create or replace function private.knp_kkm_model(p text) returns text
language sql immutable set search_path to '' as $function$
  select trim(regexp_replace(regexp_replace(regexp_replace(coalesce(p, ''),
           '[\s,(]+(?:v|ver|version|версия|верс|вер)\.?\s*\d[[:alnum:]_.-]*\)?', '', 'gi'),
           '\s+\d+(?:\.\d+)+$', ''), '[\s,(]+$', ''));
$function$;
revoke all on function private.knp_kkm_model(text) from public, anon, authenticated;

-- код ОКЭД строки «Реквизитов»: цифры из поля кода, иначе 5 цифр в начале названия (okedCode в кабинете)
create or replace function private.oked_row_code(p jsonb) returns text
language sql immutable set search_path to '' as $function$
  select coalesce(nullif(regexp_replace(coalesce(p ->> 0, ''), '\D', '', 'g'), ''), substring(coalesce(p ->> 1, '') from '^\s*(\d{5})(?!\d)'), '');
$function$;
revoke all on function private.oked_row_code(jsonb) from public, anon, authenticated;

create or replace function private.knp_diff_keys(p_req jsonb, p_reg jsonb, p_card jsonb, p_vat boolean, p_ip boolean) returns text[]
language plpgsql immutable set search_path to '' as $function$
declare out text[] := '{}'; f jsonb; v text; g text; man text; kc text[]; qc text[]; rm text; ex text[]; kr jsonb; qk jsonb;
begin
  if p_card is null or jsonb_typeof(p_card) <> 'object' then return out; end if;
  f := case when jsonb_typeof(p_req -> 'f') = 'object' then p_req -> 'f' else '{}'::jsonb end;
  -- дата регистрации — только если её нет в реестре
  v := coalesce(p_card ->> 'reg_date', '');
  if coalesce(p_reg ->> 'reg_date', '') = '' and v <> '' and private.stat_norm(f ->> 'reg_date') <> private.stat_norm(v) then out := out || 'reg_date'::text; end if;
  -- юр. адрес: кроме «введён вручную» (addr_legal_manual) при том же госадресе (addrHold)
  v := coalesce(p_card ->> 'addr_legal', ''); man := trim(coalesce(f ->> 'addr_legal_manual', ''));
  g := case when p_ip then coalesce(nullif(p_card ->> 'addr_legal', ''), nullif(p_reg ->> 'addr', '')) else coalesce(nullif(p_reg ->> 'addr', ''), nullif(p_card ->> 'addr_legal', '')) end;
  if v <> '' and not (man <> '' and (g is null or private.stat_norm(g) = private.stat_norm(man)))
     and private.stat_norm(f ->> 'addr_legal') <> private.stat_norm(v) then out := out || 'addr_legal'::text; end if;
  -- руководитель
  v := coalesce(p_card ->> 'director', '');
  if v <> '' and private.stat_norm(f ->> 'dir_name') <> private.stat_norm(v) then out := out || 'dir_name'::text; end if;
  -- ОКЭД: у ТОО с основным из реестра из КНП — дополнительные (и отдельно «другой основной»), иначе весь список
  select coalesce(array_agg(x.v ->> 0 order by x.n), '{}') into kc from jsonb_array_elements(case when jsonb_typeof(p_card -> 'oked') = 'array' then p_card -> 'oked' else '[]'::jsonb end) with ordinality x(v, n)
   where jsonb_typeof(x.v) = 'array' and coalesce(x.v ->> 0, '') ~ '^\d{5}$';
  select coalesce(array_agg(c order by n), '{}') into qc from (
    select private.oked_row_code(x.v) c, x.n from jsonb_array_elements(case when jsonb_typeof(p_req -> 'oked') = 'array' then p_req -> 'oked' else '[]'::jsonb end) with ordinality x(v, n)
     where jsonb_typeof(x.v) = 'array') s where c <> '';
  if cardinality(kc) > 0 then
    rm := case when coalesce(p_reg ->> 'kind', '') <> 'IP' and coalesce(p_reg ->> 'oked_code', '') ~ '^\d{5}$' then p_reg ->> 'oked_code' end;
    if rm is not null then
      ex := array(select x from unnest(kc) x where x <> rm order by 1);
      if ex is distinct from array(select x from unnest(qc[2:]) x where x <> rm order by 1) then out := out || 'oked'::text; end if;
      if kc[1] <> rm then out := out || 'oked_main'::text; end if;
    elsif kc[1] is distinct from qc[1] or array(select x from unnest(kc[2:]) x order by 1) is distinct from array(select x from unnest(qc[2:]) x order by 1) then
      out := out || 'oked'::text;
    end if;
  end if;
  -- НДС
  if jsonb_typeof(p_card -> 'vat') = 'object' and jsonb_typeof(p_card -> 'vat' -> 'payer') = 'boolean'
     and (p_vat is distinct from (p_card -> 'vat' ->> 'payer')::boolean
          or ((p_card -> 'vat' ->> 'payer')::boolean and coalesce(p_card -> 'vat' ->> 'date', '') <> '' and (f ->> 'vat_date') is distinct from (p_card -> 'vat' ->> 'date'))) then
    out := out || 'vat'::text;
  end if;
  -- коды УГД (по месту жительства — только у ИП)
  if coalesce(p_card -> 'ugd' ->> 'code', '') <> '' and coalesce(substring(coalesce(f ->> 'kgd', '') from '\d{4}'), '') <> p_card -> 'ugd' ->> 'code' then out := out || 'kgd'::text; end if;
  if p_ip and coalesce(p_card -> 'ugd2' ->> 'code', '') <> '' and coalesce(substring(coalesce(f ->> 'kgd2', '') from '\d{4}'), '') <> p_card -> 'ugd2' ->> 'code' then out := out || 'kgd2'::text; end if;
  -- ККМ: другой набор рег. номеров, нет даты постановки, которая есть в КНП, или записано полным адресом / маркой с версией
  if jsonb_typeof(p_card -> 'kkm') = 'array' then
    select coalesce(jsonb_agg(jsonb_build_array(private.knp_kkm_model(x.v ->> 'model'), upper(regexp_replace(coalesce(x.v ->> 'reg_no', ''), '\s', '', 'g')),
             coalesce(nullif(x.v ->> 'addr_short', ''), x.v ->> 'addr', ''), case when coalesce(x.v ->> 'reg_date', '') ~ '^\d{4}-\d{2}-\d{2}$' then x.v ->> 'reg_date' else '' end)), '[]'::jsonb)
      into kr from jsonb_array_elements(p_card -> 'kkm') x(v) where jsonb_typeof(x.v) = 'object';
    qk := case when jsonb_typeof(p_req -> 'kkm') = 'array' then p_req -> 'kkm' else '[]'::jsonb end;
    if coalesce((select string_agg(x.v ->> 1, '|' order by x.v ->> 1) from jsonb_array_elements(kr) x(v) where x.v ->> 1 <> ''), '')
         <> coalesce((select string_agg(k, '|' order by k) from (select upper(regexp_replace(coalesce(y.r ->> 1, ''), '\s', '', 'g')) k from jsonb_array_elements(qk) y(r) where jsonb_typeof(y.r) = 'array') s where k <> ''), '')
       or exists (select 1 from jsonb_array_elements(kr) x(v) where x.v ->> 3 <> ''
                   and not exists (select 1 from jsonb_array_elements(qk) y(r) where jsonb_typeof(y.r) = 'array'
                                    and upper(regexp_replace(coalesce(y.r ->> 1, ''), '\s', '', 'g')) = x.v ->> 1 and coalesce(y.r ->> 5, '') <> ''))
       or exists (select 1 from jsonb_array_elements(kr) x(v) join jsonb_array_elements(qk) y(r) on jsonb_typeof(y.r) = 'array' and x.v ->> 1 <> ''
                   and upper(regexp_replace(coalesce(y.r ->> 1, ''), '\s', '', 'g')) = x.v ->> 1
                  where (x.v ->> 2 <> '' and private.stat_norm(y.r ->> 4) <> private.stat_norm(x.v ->> 2))
                     or (x.v ->> 0 <> '' and private.stat_norm(y.r ->> 0) <> private.stat_norm(x.v ->> 0))) then
      out := out || 'kkm'::text;
    end if;
  end if;
  return out;
end $function$;
revoke all on function private.knp_diff_keys(jsonb, jsonb, jsonb, boolean, boolean) from public, anon, authenticated;
comment on function private.knp_diff_keys(jsonb, jsonb, jsonb, boolean, boolean) is
  'Ключи отличий снимка КНП от «Реквизитов» — те же правила, что knpDiff в cabinet/index.html. Меняешь одно — поправь другое.';

-- ИП ли фирма: вид из КНП, потом из реестра, потом по БИН/ИИН (5-я цифра 4–6 — юрлицо), как govIP в кабинете
create or replace function private.gov_is_ip(p_card jsonb, p_reg jsonb, p_bin text) returns boolean
language sql immutable set search_path to '' as $function$
  select case when coalesce(p_card ->> 'kind', '') <> '' then p_card ->> 'kind' = 'IP'
              when coalesce(p_reg ->> 'kind', '') <> '' then p_reg ->> 'kind' = 'IP'
              else coalesce(p_bin, '') !~ '^\d{4}[456]' end;
$function$;
revoke all on function private.gov_is_ip(jsonb, jsonb, text) from public, anon, authenticated;

-- ===== 2. Что у фирмы ждёт проверки (как строка «Требует решения» на Главной: govFilled + govPending) =====
-- {knp:[ключи], stat:[ключи]}: снимок не «Сверено» — заполненное само + отличия
create or replace function private.gov_req_pending(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path to '' as $function$
declare c record; kn text[] := '{}'; st text[] := '{}';
begin
  select co.requisites, co.registry, co.kgd_card, co.stat_card, co.vat_payer, co.bin into c from public.companies co where co.id = p_company;
  if not found then return jsonb_build_object('knp', '[]'::jsonb, 'stat', '[]'::jsonb); end if;
  if c.kgd_card is not null and not (c.kgd_card ? 'seen_at') then
    kn := array(select distinct x from (
            select jsonb_array_elements_text(case when jsonb_typeof(c.kgd_card -> 'filled') = 'array' then c.kgd_card -> 'filled' else '[]'::jsonb end) x
            union all select unnest(private.knp_diff_keys(coalesce(c.requisites, '{}'::jsonb), coalesce(c.registry, '{}'::jsonb), c.kgd_card, c.vat_payer,
                                                         private.gov_is_ip(c.kgd_card, c.registry, c.bin)))) s
          where x in ('oked', 'oked_main', 'reg_date', 'addr_legal', 'dir_name', 'kgd', 'kgd2', 'vat', 'kkm', 'banks') order by 1);
  end if;
  if c.stat_card is not null and not (c.stat_card ? 'seen_at') then
    st := array(select distinct x from (
            select jsonb_array_elements_text(case when jsonb_typeof(c.stat_card -> 'filled') = 'array' then c.stat_card -> 'filled' else '[]'::jsonb end) x
            union all select unnest(private.stat_diff_keys(coalesce(c.requisites, '{}'::jsonb), private.stat_main_src(c.registry, c.kgd_card), c.stat_card))) s
          where x in ('oked', 'reg_date', 'dir_name') order by 1);
  end if;
  return jsonb_build_object('knp', to_jsonb(kn), 'stat', to_jsonb(st));
end $function$;
revoke all on function private.gov_req_pending(uuid) from public, anon, authenticated;

-- название и текст задачи по тому, что ждёт проверки (p_pend — из gov_req_pending), p_imp — строки «Важно: …»
create or replace function private.gov_req_text(p_company uuid, p_name text, p_pend jsonb, p_imp jsonb) returns text[]
language plpgsql stable security definer set search_path to '' as $function$
declare ks text[]; n int; what text; src text; c record;
begin
  select co.kgd_card_at, co.stat_card_at into c from public.companies co where co.id = p_company;
  ks := array(select distinct x from (select jsonb_array_elements_text(p_pend -> 'knp') x union all select jsonb_array_elements_text(p_pend -> 'stat')) s order by 1);
  n := cardinality(ks);
  select string_agg(case x when 'oked' then 'ОКЭД' when 'oked_main' then 'основной ОКЭД' when 'reg_date' then 'дата регистрации' when 'addr_legal' then 'юридический адрес'
                           when 'dir_name' then 'руководитель' when 'kgd' then 'код УГД по месту нахождения' when 'kgd2' then 'код УГД по месту жительства'
                           when 'vat' then 'НДС' when 'kkm' then 'кассовые аппараты (ККМ)' when 'banks' then 'банковские счета' else x end, ', ') into what from unnest(ks) x;
  src := concat_ws('; ',
    case when jsonb_array_length(p_pend -> 'knp') > 0 then 'кабинет налогоплательщика' || coalesce(', ' || to_char(c.kgd_card_at at time zone 'Asia/Almaty', 'DD.MM'), '') end,
    case when jsonb_array_length(p_pend -> 'stat') > 0 then 'статистика' || coalesce(', ' || to_char(c.stat_card_at at time zone 'Asia/Almaty', 'DD.MM'), '') end);
  return array[
    left('Реквизиты от роботов: ' || n || ' ' || case when n % 10 = 1 and n % 100 <> 11 then 'поле' when n % 10 between 2 and 4 and n % 100 not between 12 and 14 then 'поля' else 'полей' end
         || ' — проверить и принять · ' || p_name, 300),
    'Роботы принесли данные фирмы, которые отличаются от «Реквизитов» или заполнили пустое: ' || coalesce(what, '—') || ' (' || coalesce(nullif(src, ''), 'роботы') || ').' || E'\n'
      || coalesce((select string_agg(x, E'\n') from jsonb_array_elements_text(case when jsonb_typeof(p_imp) = 'array' then p_imp else '[]'::jsonb end) x) || E'\n', '')
      || 'Отметьте ниже, что принять, и нажмите «Принять отмеченное»; если принимать не нужно — «Сверено». '
      || 'Всё то же — в [«Реквизиты» фирмы](#f-' || p_company || '/team) → «⟳ Сверить с госпорталами».'];
end $function$;
revoke all on function private.gov_req_text(uuid, text, jsonb, jsonb) from public, anon, authenticated;

-- ===== 3. Задача «Реквизиты от роботов» =====
-- Одна открытая задача на фирму и человека: есть открытая (govreq: или старая stat:) — обновляем название (N) и текст, новую не ставим.
-- Кому — как прежде: владелец, главный бухгалтер, сопровождение фирмы (нет их — администраторы ESEP); p_admin_only — только администраторам ESEP
-- (разовая раздача при выкладке, ответ Жанны 07.12.2026). p_imp — строки «Важно: …» (важные изменения КНП), копятся в opts.govreq.imp.
-- Ничего не ждёт проверки — закрывает открытые. Возвращает число новых задач.
create or replace function private.gov_req_task(p_company uuid, p_imp text[] default '{}', p_admin_only boolean default false) returns integer
language plpgsql security definer set search_path to '' as $function$
declare c record; a record; kid uuid; n int := 0; pend jsonb; tx text[]; imp jsonb; t record;
begin
  select id, name into c from public.companies where id = p_company and archived_at is null;
  if c.id is null then return 0; end if;
  pend := private.gov_req_pending(p_company);
  if jsonb_array_length(pend -> 'knp') + jsonb_array_length(pend -> 'stat') = 0 then perform private.gov_req_sync(p_company); return 0; end if;
  for a in
    select pa.user_id from public.platform_admins pa where p_admin_only
    union
    select m.user_id from public.memberships m
     where not p_admin_only and m.company_id = p_company and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)
    union
    select pa.user_id from public.platform_admins pa
     where not p_admin_only and not exists (select 1 from public.memberships m where m.company_id = p_company
                        and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role))
  loop
    select ut.id, ut.opts into t from public.user_tasks ut
     where (ut.auto_key like 'govreq:' || p_company || ':%:' || a.user_id or ut.auto_key like 'stat:' || p_company || ':%:' || a.user_id)
       and ut.status <> 'done' order by ut.created_at desc limit 1;
    imp := (select coalesce(jsonb_agg(distinct x), '[]'::jsonb) from (
              select jsonb_array_elements_text(case when jsonb_typeof(t.opts -> 'govreq' -> 'imp') = 'array' then t.opts -> 'govreq' -> 'imp' else '[]'::jsonb end) x
              union select unnest(coalesce(p_imp, '{}'))) s);
    tx := private.gov_req_text(p_company, c.name, pend, imp);
    if t.id is not null then
      update public.user_tasks set title = tx[1], body = tx[2], updated_at = now(),
             opts = coalesce(opts, '{}'::jsonb) || jsonb_build_object('govreq', jsonb_build_object('imp', imp))
       where id = t.id;
      continue;
    end if;
    kid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key, opts)
    values (tx[1], tx[2], a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false,
            'govreq:' || p_company || ':' || to_char(now() at time zone 'Asia/Almaty', 'YYYYMMDDHH24MISS') || ':' || a.user_id,
            jsonb_build_object('govreq', jsonb_build_object('imp', imp)))
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); n := n + 1; end if;
  end loop;
  return n;
end $function$;
revoke all on function private.gov_req_task(uuid, text[], boolean) from public, anon, authenticated;

-- открытые задачи «Реквизиты от роботов» (и старые «Реквизиты из статистики») фирмы: ничего не ждёт проверки — закрыть сами,
-- иначе — свежие N и текст. Вызывается после «Принять отмеченное» и «Сверено» (kgd_apply, kgd_seen, stat_apply, stat_seen, gov_req_check)
create or replace function private.gov_req_sync(p_company uuid) returns void
language plpgsql security definer set search_path to '' as $function$
declare pend jsonb; t record; tx text[]; nm text;
begin
  pend := private.gov_req_pending(p_company);
  if jsonb_array_length(pend -> 'knp') + jsonb_array_length(pend -> 'stat') = 0 then
    update public.user_tasks ut set status = 'done', done_at = now(), updated_at = now()
     where (ut.auto_key like 'govreq:' || p_company || ':%' or ut.auto_key like 'stat:' || p_company || ':%') and ut.status <> 'done';
    return;
  end if;
  select name into nm from public.companies where id = p_company;
  for t in select ut.id, ut.opts, ut.title, ut.body from public.user_tasks ut
            where (ut.auto_key like 'govreq:' || p_company || ':%' or ut.auto_key like 'stat:' || p_company || ':%') and ut.status <> 'done' loop
    tx := private.gov_req_text(p_company, nm, pend, t.opts -> 'govreq' -> 'imp');
    if tx[1] is distinct from t.title or tx[2] is distinct from t.body then update public.user_tasks set title = tx[1], body = tx[2], updated_at = now() where id = t.id; end if;
  end loop;
end $function$;
revoke all on function private.gov_req_sync(uuid) from public, anon, authenticated;

-- из кабинета после «Принять отмеченное» / «✎ изменить» в задаче или окне сверки: пересчитать и закрыть задачу, если всё сверено.
-- Права — как у «Сверено»: req_edit или администратор ESEP
create or replace function public.gov_req_check(p_company uuid) returns void
language plpgsql volatile security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then raise exception 'Нет прав на реквизиты фирмы'; end if;
  perform private.gov_req_sync(p_company);
end $function$;
revoke all on function public.gov_req_check(uuid) from public, anon;
grant execute on function public.gov_req_check(uuid) to authenticated, service_role;

-- прежние функции задачи статистики — через новую (кто бы их ни вызвал)
create or replace function private.stat_change_task(p_company uuid, p_keys text[]) returns integer
language sql security definer set search_path to '' as $function$
  select private.gov_req_task(p_company, '{}'::text[], false);
$function$;
revoke all on function private.stat_change_task(uuid, text[]) from public, anon, authenticated;

create or replace function private.stat_task_close(p_company uuid) returns void
language sql security definer set search_path to '' as $function$
  select private.gov_req_sync(p_company);
$function$;
revoke all on function private.stat_task_close(uuid) from public, anon, authenticated;

-- ===== 4. kgd_apply, kgd_seen: в конце — пересчитать / закрыть задачу (тела — из 20261206_kgd_card.sql без изменений, кроме последней строки) =====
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
  perform private.gov_req_sync(p_company);   -- 07.12.2026: всё сверено — задача «Реквизиты от роботов» закрывается сама
  return req;
end $function$;
revoke all on function public.kgd_apply(uuid, jsonb) from public, anon;
grant execute on function public.kgd_apply(uuid, jsonb) to authenticated, service_role;

create or replace function public.kgd_seen(p_company uuid) returns void
language plpgsql volatile security definer set search_path to '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Отметить сверку могут владелец, главный бухгалтер и сопровождение';
  end if;
  update public.companies c set kgd_card = c.kgd_card || jsonb_build_object('filled', '[]'::jsonb, 'seen_at', now())
   where c.id = p_company and c.kgd_card is not null;
  perform private.gov_req_sync(p_company);   -- 07.12.2026
end $function$;
revoke all on function public.kgd_seen(uuid) from public, anon;
grant execute on function public.kgd_seen(uuid) to authenticated, service_role;
-- stat_apply и stat_seen не меняются: они зовут private.stat_task_close — теперь это gov_req_sync.

-- ===== 5. kgd_card_save — тело из 20261206_knp_vat_fix.sql; изменения 07.12.2026 =====
--   · смена адреса, УГД, НДС, ККМ между снимками — не отдельные задачи (knp_task), а строка «Важно: …» в задаче «Реквизиты от роботов»;
--     смена статуса — отдельной задачей, как было;
--   · задача «Реквизиты от роботов» ставится и на первый снимок: есть заполненное само или отличия от «Реквизитов» (knp_diff_keys)
--     и снимок не «тот же и сверенный».
create or replace function public.kgd_card_save(p_company uuid, p_card jsonb) returns jsonb
language plpgsql volatile security definer set search_path to '' as $function$
declare req jsonb; f jsonb; ok jsonb; filled text[] := '{}'; changes text[] := '{}'; was jsonb; prev jsonb; reg jsonb; vp boolean;
  card jsonb; ul boolean; rm text; v text; tn int := 0; lnk text; dmy text; o text; nw text; kk jsonb; bk jsonb; bchg boolean := false;
  imp text[] := '{}'; bin text; pend jsonb;
begin
  if p_card is null or jsonb_typeof(p_card) <> 'object' then raise exception 'Нужен снимок (объект)'; end if;
  if length(p_card::text) > 60000 then raise exception 'Снимок больше 60 КБ'; end if;
  select coalesce(c.requisites, '{}'::jsonb), c.kgd_card -> 'filled', c.kgd_card, coalesce(c.registry, '{}'::jsonb), c.vat_payer, c.bin
    into req, was, prev, reg, vp, bin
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

  -- ---- изменилось в КНП по сравнению с прошлым снимком ----
  -- адрес, УГД, НДС, ККМ — строкой «Важно: …» в задаче «Реквизиты от роботов» (ответ Жанны 07.12.2026); статус — отдельной задачей
  if prev is not null then
    lnk := '[«Реквизиты»](#f-' || p_company || '/team)';
    -- юридический адрес / адрес регистрации
    o := trim(coalesce(prev ->> 'addr_legal', '')); nw := trim(coalesce(card ->> 'addr_legal', ''));
    -- отличие только в полном/коротком виде одного адреса (старые снимки хранили короткий) — не смена: сравниваем и короткие виды
    if nw <> '' and o <> '' and private.stat_norm(o) <> private.stat_norm(nw)
       and private.stat_norm(coalesce(nullif(prev ->> 'addr_short', ''), o)) <> private.stat_norm(coalesce(nullif(card ->> 'addr_short', ''), nw)) then
      changes := changes || 'addr_legal'::text;
      imp := imp || left('Важно: в кабинете налогоплательщика сменился юридический адрес — было «' || o || '», стало «' || nw || '». После принятия внесите адрес в 1С и в договоры.', 900);
    end if;
    -- код УГД по месту нахождения
    o := coalesce(prev -> 'ugd' ->> 'code', ''); nw := coalesce(card -> 'ugd' ->> 'code', '');
    if nw ~ '^\d{4}$' and o ~ '^\d{4}$' and o <> nw then
      changes := changes || 'kgd'::text;
      imp := imp || ('Важно: фирма сменила УГД — теперь ' || private.knp_ugd_label(card -> 'ugd') || ' (было ' || coalesce(private.knp_ugd_label(prev -> 'ugd'), o) || '). '
        || 'Налоги платите и отчёты сдавайте по коду ' || nw || '; проверьте код в 1С и в шаблонах платёжек.');
    end if;
    -- статус налогоплательщика («Дополнительные сведения») — отдельная задача, как прежде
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
      imp := imp || case when (card -> 'vat' ->> 'payer')::boolean
        then 'Важно: фирма поставлена на учёт по НДС' || dmy || ' — после принятия проверьте учётную политику и ставку НДС в 1С и формы отчётности (300.00).'
        else 'Важно: фирма снята с учёта по НДС — после принятия проверьте 1С и формы отчётности.' end;
    end if;
    -- список ККМ
    o := private.knp_kkm_key(prev -> 'kkm'); nw := private.knp_kkm_key(card -> 'kkm');
    if o is not null and nw is not null and o <> nw then
      changes := changes || 'kkm'::text;
      imp := imp || ('Важно: в кабинете налогоплательщика изменился список ККМ — было ' || cardinality(string_to_array(nullif(o, ''), '|')) || ', стало ' || cardinality(string_to_array(nullif(nw, ''), '|'))
        || '. После принятия проверьте ККМ в 1С и договор с ОФД.');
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

  -- ---- задача «Реквизиты от роботов» (07.12.2026): первый снимок, данные изменились или есть «Важно: …».
  --      Тот же снимок (сверенный или нет) задачу клиентам не ставит: накопленное до выкладки висит у администратора ESEP (ответ Жанны 07.12.2026) ----
  if prev is null or not private.knp_same(prev, card) or cardinality(imp) > 0 then
    pend := private.gov_req_pending(p_company);
    if jsonb_array_length(pend -> 'knp') > 0 or cardinality(imp) > 0 then tn := tn + private.gov_req_task(p_company, imp, false); end if;
  end if;
  return jsonb_build_object('filled', to_jsonb(filled), 'changes', to_jsonb(changes), 'tasks', tn);
end $function$;
revoke all on function public.kgd_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.kgd_card_save(uuid, jsonb) to service_role;

-- ===== 6. stat_card_save — тело из 20261206_stat_card_3.sql; 07.12.2026: задача — «Реквизиты от роботов» (gov_req_task), условие то же =====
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
    tn := private.gov_req_task(p_company, '{}'::text[], false);
  end if;
  return jsonb_build_object('filled', to_jsonb(filled), 'diff', to_jsonb(diff), 'tasks', tn);
end $function$;
revoke all on function public.stat_card_save(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.stat_card_save(uuid, jsonb) to service_role;

-- ===== 7. my_tasks: признак задачи «Реквизиты от роботов» — gov = id фирмы (для блока сверки в задаче) =====
-- Тело my_tasks есть только в базе — правка заменой строки, как в 20261202_dtkt_task_and_run_button.sql; повторно не добавляет.
do $$
declare d text;
begin
  d := pg_get_functiondef('public.my_tasks()'::regprocedure);
  if position('''gov'',' in d) = 0 then
    -- нужного места нет (тело на этой базе другое) — не ошибка: пропускаем, чтобы не остановить применение остальных файлов; блок в задаче тогда просто не появится
    if position('''opts'', t.opts,' in d) = 0 then raise notice 'my_tasks: не найдено место для признака gov — пропущено';
    else
      d := replace(d, '''opts'', t.opts,', '''opts'', t.opts, ''gov'', case when t.auto_key like ''govreq:%'' or t.auto_key like ''stat:%'' then split_part(t.auto_key, '':'', 2) end,');
      execute d;
    end if;
  end if;
end $$;

-- ===== 8. Разово: накопленные несверенные отличия — задача только администратору ESEP (ответ Жанны 07.12.2026, вопрос 2) =====
-- Повторяемо: фирмы, где уже есть открытая «Реквизиты от роботов» / «Реквизиты из статистики», не трогаем.
-- Ошибка по одной фирме не останавливает применение файла: фирма пропускается с notice.
do $$
declare r record;
begin
  for r in select c.id from public.companies c
            where c.archived_at is null and (c.kgd_card is not null or c.stat_card is not null)
              and not exists (select 1 from public.user_tasks t where (t.auto_key like 'govreq:' || c.id || ':%' or t.auto_key like 'stat:' || c.id || ':%') and t.status <> 'done') loop
    begin
      perform private.gov_req_task(r.id, '{}'::text[], true);   -- ничего не ждёт проверки — задачи не будет
    exception when others then raise notice 'gov_req_task %: %', r.id, sqlerrm;
    end;
  end loop;
end $$;
