-- «Реквизиты моих фирм»: пароли порталов (маска / «внесён») и коды УГД по каждой форме — одной выборкой на все фирмы пользователя
-- (карточка docs/tasks/2026-12-08-rekvizity-pechat.md, ответы Жанны 08.12.2026 17:50). Повторный запуск безопасен.

-- пароли и ключ ЭЦП в хранилище ESEP по всем фирмам пользователя: статус у всех пользователей фирмы («внесён / нет»),
-- маска и длина — только тем, кто меняет реквизиты (как firm_secrets_get); шифротекст и данные владельца ключа не отдаются
create or replace function public.my_secrets_state()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', s.company_id, 'kind', s.kind, 'status', s.status,
      'mask', case when e.ed then s.mask end, 'len', case when e.ed then s.len end) order by s.company_id, s.kind), '[]'::jsonb)
  from public.firm_secrets s
  join public.memberships m on m.company_id = s.company_id and m.user_id = auth.uid()
  cross join lateral (select public.role_can(m.role::text, 'req_edit') as ed) e
  where auth.uid() is not null;
$$;
revoke all on function public.my_secrets_state() from public, anon;
grant execute on function public.my_secrets_state() to authenticated;

-- коды УГД (ОГД) по каждой налоговой форме: из последней принятой декларации этой формы (робот «Мониторинг КН»);
-- 700 и 870 могут сдаваться не в тот УГД, что 200/300/910 (ответ Жанны 08.12.2026, вопрос 3). Форма — первые 3 цифры кода
create or replace function public.my_tax_form_ugd()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', x.company_id, 'form', x.f3, 'codes', x.codes)), '[]'::jsonb)
  from (
    select distinct on (c.company_id, c.f3) c.company_id, c.f3, c.codes
    from (
      select s.company_id, left(s.form_code, 3) as f3, s.acc_ogd as codes, s.acc_date as d, 1 as pri
      from public.tax_form_seen s
      join public.memberships m on m.company_id = s.company_id and m.user_id = auth.uid()
      where jsonb_typeof(s.acc_ogd) = 'array' and jsonb_array_length(s.acc_ogd) > 0
      union all
      select f.company_id, left(f.form_code, 3), coalesce(nullif(to_jsonb(f.ogd_accepted), '[]'::jsonb),
          private.kn_ogd_codes(case when jsonb_typeof(to_jsonb(f.raw)) = 'object' then (select e.value from jsonb_each_text(to_jsonb(f.raw)) e where e.key ~* 'огд' limit 1) end)), f.doc_date, 2
      from public.tax_filings f
      join public.memberships m on m.company_id = f.company_id and m.user_id = auth.uid()
      where f.accepted and (f.ogd_accepted is not null or jsonb_typeof(to_jsonb(f.raw)) = 'object')
    ) c
    where jsonb_typeof(c.codes) = 'array' and jsonb_array_length(c.codes) > 0
    order by c.company_id, c.f3, c.d desc nulls last, c.pri
  ) x
  where auth.uid() is not null;
$$;
revoke all on function public.my_tax_form_ugd() from public, anon;
grant execute on function public.my_tax_form_ugd() to authenticated;

-- текст отказа про пароль в поле реквизитов: кнопка теперь «Внести пароль» (решение Жанны 08.12.2026)
create or replace function public.firm_requisites_save(p_company uuid, p_req jsonb, p_tags text[])
returns void language plpgsql security definer set search_path to 'public', 'private' as $function$
begin
  if not private.has_role(p_company, array['owner','chief_accountant','service']::member_role[]) then
    raise exception 'Менять реквизиты могут владелец, главный бухгалтер и сопровождение — у вас нет доступа';
  end if;
  if p_req is null or jsonb_typeof(p_req) <> 'object' then raise exception 'Реквизиты переданы в неверном виде'; end if;
  if length(p_req::text) > 60000 then raise exception 'Слишком много данных в реквизитах — сократите примечания'; end if;
  -- пароли открытым текстом в реквизитах не храним: поле или портал с названием «пароль», «password», «пин-код» не сохраняется
  if exists (
    select 1 from jsonb_array_elements(coalesce(p_req->'extra','[]'::jsonb) || coalesce(p_req->'portals_x','[]'::jsonb)) r
    where (r->>0) ~* '(парол|password|passwd|пин.?код|pin.?code)'
  ) then
    raise exception 'Пароль в поле реквизитов не сохраняется — пароли хранятся в зашифрованном хранилище ESEP: «Доступы к порталам» → «Внести пароль»';
  end if;
  update public.companies set requisites = p_req,
    tags = coalesce((select array_agg(distinct btrim(t)) from unnest(coalesce(p_tags, '{}'::text[])) t where btrim(t) <> '' and length(btrim(t)) <= 40), '{}'::text[])
  where id = p_company;
end $function$;
