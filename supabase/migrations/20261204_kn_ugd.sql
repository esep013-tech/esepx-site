-- Коды УГД из принятых ФНО (карточка docs/tasks/2026-12-04-kn-ugd.md, задача t161, правило Жанны 04.12.2026):
--   первый код ОГД в принятой ФНО 100/200/220/300/910 — по месту нахождения (requisites.f.kgd);
--   второй код у ИП — по месту жительства (requisites.f.kgd2).
-- Идемпотентно. Порядок: esep-test → проверка → (после «в бой») esep-cabinet. Потом — функция robot-api (пишет acc_*).
--
-- 1) tax_form_seen: последняя ПРИНЯТАЯ сдача формы (acc_period_key, acc_date) и коды ОГД в порядке «Мои документы» (acc_ogd).
--    Старые поля (last_period_key, ogd) — последняя сдача любой формы, коды отсортированы: для правила «первый/второй» не годятся.
-- 2) kn_ugd(company)               — коды из самой свежей принятой формы 100/200/220/300/910.
--    Пока robot-api не записал acc_* — берёт принятую сдачу из tax_filings (raw — строка «Мои документы», порядок кодов сохранён).
-- 3) kn_ugd_apply(company, field)  — записать код в реквизиты (kgd или kgd2) с kgd_src = «ФНО <форма> за <период>».
--    Право — req_edit (владелец, главный бухгалтер, сопровождение; role_rights) или администратор ESEP.
--
-- Проверка, кто ещё пишет kgd_src (в репозитории — никто, только кабинет показывает):
--   select n.nspname, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace where p.prosrc ilike '%kgd_src%';

-- ===== 1 =====
alter table public.tax_form_seen add column if not exists acc_period_key text;
alter table public.tax_form_seen add column if not exists acc_date date;
alter table public.tax_form_seen add column if not exists acc_ogd jsonb;

-- ===== 2 =====
-- период '2026-Q3' → '3 квартал 2026', '2026-H1' → '1 полугодие 2026', '2025-Y' → '2025 год', '2026-M05' → '05.2026'
create or replace function private.kn_period_text(p text)
returns text
language sql
immutable
set search_path to ''
as $$
  select case
    when p ~ '^\d{4}-Q\d$' then substr(p, 7, 1) || ' квартал ' || left(p, 4)
    when p ~ '^\d{4}-H\d$' then substr(p, 7, 1) || ' полугодие ' || left(p, 4)
    when p ~ '^\d{4}-M\d{2}$' then substr(p, 7, 2) || '.' || left(p, 4)
    when p ~ '^\d{4}-Y$' then left(p, 4) || ' год'
    else p
  end;
$$;

-- коды ОГД (4 цифры) из текста — по порядку, без повторов
create or replace function private.kn_ogd_codes(p text)
returns jsonb
language sql
immutable
set search_path to ''
as $$
  select coalesce(jsonb_agg(x.code order by x.n), '[]'::jsonb)
  from (
    select distinct on (r.m[1]) r.m[1] as code, r.n
    from regexp_matches(coalesce(p, ''), '(\d{4})', 'g') with ordinality as r(m, n)
    order by r.m[1], r.n
  ) x;
$$;

-- {form, period_key, period, date, codes:[…], kgd, kgd2, src} или null, если принятых форм 100/200/220/300/910 нет
create or replace function public.kn_ugd(p_company uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare r record;
begin
  if not (private.is_member(p_company) or private.is_admin()) then raise exception 'Нет доступа к фирме'; end if;
  select * into r from (
    select s.form_code, s.acc_period_key as pk, s.acc_date as d, s.acc_ogd as codes, 1 as pri
    from public.tax_form_seen s
    where s.company_id = p_company and left(s.form_code, 3) in ('100', '200', '220', '300', '910')
      and s.acc_period_key is not null and jsonb_typeof(s.acc_ogd) = 'array' and jsonb_array_length(s.acc_ogd) > 0
    union all
    select f.form_code, f.period_key, nullif(f.doc_date::text, '')::date,
      private.kn_ogd_codes((select e.value from jsonb_each_text(to_jsonb(f.raw)) e where e.key ~* 'огд' limit 1)), 2
    from public.tax_filings f
    where f.company_id = p_company and f.accepted and left(f.form_code, 3) in ('100', '200', '220', '300', '910')
      and jsonb_typeof(to_jsonb(f.raw)) = 'object'
  ) c
  where jsonb_array_length(c.codes) > 0
  order by c.d desc nulls last, c.pri, c.pk desc
  limit 1;
  if not found then return null; end if;
  return jsonb_build_object(
    'form', r.form_code, 'period_key', r.pk, 'period', private.kn_period_text(r.pk), 'date', r.d,
    'codes', r.codes, 'kgd', r.codes ->> 0, 'kgd2', r.codes ->> 1,
    'src', 'ФНО ' || r.form_code || coalesce(' за ' || private.kn_period_text(r.pk), ''));
end;
$$;

-- записать код из ФНО в реквизиты: p_field = 'kgd' | 'kgd2'; p_label — «код — название» из справочника кабинета (должна начинаться с кода)
create or replace function public.kn_ugd_apply(p_company uuid, p_field text, p_label text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare u jsonb; code text; val text; req jsonb;
begin
  if p_field not in ('kgd', 'kgd2') then raise exception 'Поле: kgd или kgd2'; end if;
  if not (private.is_admin() or public.firm_can(p_company, 'req_edit')) then
    raise exception 'Менять реквизиты могут владелец, главный бухгалтер и сопровождение';
  end if;
  u := public.kn_ugd(p_company);
  code := u ->> p_field;
  if code is null then raise exception 'В принятых ФНО нет кода для этого поля'; end if;
  val := case when p_label is not null and left(p_label, 4) = code and length(p_label) <= 200 then p_label else code end;
  update public.companies c
     set requisites = coalesce(c.requisites, '{}'::jsonb)
       || jsonb_build_object('f', coalesce(c.requisites -> 'f', '{}'::jsonb) || jsonb_build_object(p_field, val, p_field || '_src', u ->> 'src'))
   where c.id = p_company
  returning c.requisites into req;
  if req is null then raise exception 'Фирма не найдена'; end if;
  return req;
end;
$$;

revoke all on function private.kn_period_text(text) from public, anon;
revoke all on function private.kn_ogd_codes(text) from public, anon;
revoke all on function public.kn_ugd(uuid) from public, anon;
revoke all on function public.kn_ugd_apply(uuid, text, text) from public, anon;
grant execute on function private.kn_period_text(text) to authenticated, service_role;
grant execute on function private.kn_ogd_codes(text) to authenticated, service_role;
grant execute on function public.kn_ugd(uuid) to authenticated, service_role;
grant execute on function public.kn_ugd_apply(uuid, text, text) to authenticated, service_role;

-- Проверка после применения (esep-test):
--   select private.kn_period_text('2026-H1'), private.kn_ogd_codes('6003, 6007 6003');   -- «1 полугодие 2026», ["6003","6007"]
--   select column_name, data_type from information_schema.columns where table_name = 'tax_form_seen' and column_name like 'acc_%';
--   kn_ugd проверяет вошедшего (auth.uid) — из SQL-редактора проверять так:
--   select set_config('request.jwt.claims', json_build_object('sub', '<id владельца>', 'role', 'authenticated')::text, true), public.kn_ugd('<id фирмы>');
