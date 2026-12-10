-- Телефон для связи — обязателен (карточка docs/tasks/2026-12-10-telefon-obyazatelno.md; решение Жанны 10.12.2026, 21:35).
-- ESEP звонит владельцу перед выдачей копии ключа ЭЦП или пароля. Номер видят только сам человек и администратор ESEP:
-- отдельная закрытая таблица, не profiles.phone (тот — телефон входа, его видят участники фирмы). Без номера заявку на копию не принять.
-- Формат — только Казахстан: +7 7xx xxx xx xx (хранится как +77xxxxxxxxx).

create table if not exists private.user_phone (
  user_id uuid primary key references auth.users(id) on delete cascade,
  phone text not null check (phone ~ '^\+77\d{9}$'),
  set_at timestamptz not null default now(),
  prev_phone text,                 -- прежний номер: смена видна администратору («номер изменён …»)
  prev_set_at timestamptz
);
alter table private.user_phone enable row level security;
revoke all on private.user_phone from public, anon, authenticated;

-- приведение к +77xxxxxxxxx: «8 777 …», «7 777 …», «+7 (777) …», «777 …»; не подходит — null
create or replace function private.phone_norm(p text)
returns text language plpgsql immutable set search_path = '' as $$
declare d text := regexp_replace(coalesce(p, ''), '\D', '', 'g');
begin
  if coalesce(p, '') ~ '[^0-9+()\s.-]' then return null; end if;   -- буквы и прочее — не номер
  if length(d) = 11 and left(d, 1) in ('7', '8') then d := substr(d, 2);
  elsif length(d) <> 10 then return null; end if;
  if d !~ '^7\d{9}$' then return null; end if;
  if coalesce(p, '') ~ '^\s*\+' and regexp_replace(p, '\D', '', 'g') !~ '^7' then return null; end if;   -- +1…, +998… — не РК
  return '+7' || d;
end $$;
revoke all on function private.phone_norm(text) from public, anon, authenticated;

-- свой номер: {phone, set_at} или null
create or replace function public.my_phone()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('phone', u.phone, 'set_at', u.set_at) from private.user_phone u where u.user_id = auth.uid();
$$;
revoke all on function public.my_phone() from public, anon;
grant execute on function public.my_phone() to authenticated;

-- указать или сменить свой номер; прежний сохраняется в prev_* (номера в общие журналы не пишем — их видят участники фирмы)
create or replace function public.set_my_phone(p text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v text := private.phone_norm(p); o private.user_phone;
begin
  if auth.uid() is null then raise exception 'Войдите в кабинет'; end if;
  if v is null then raise exception 'Телефон — в формате +7 7xx xxx xx xx'; end if;
  select * into o from private.user_phone where user_id = auth.uid() for update;
  if o.user_id is null then
    insert into private.user_phone(user_id, phone) values (auth.uid(), v);
  elsif o.phone <> v then
    update private.user_phone set prev_phone = o.phone, prev_set_at = o.set_at, phone = v, set_at = now() where user_id = auth.uid();
  end if;
  return jsonb_build_object('ok', true, 'phone', v);
end $$;
revoke all on function public.set_my_phone(text) from public, anon;
grant execute on function public.set_my_phone(text) to authenticated;

-- администратору ESEP: номера для связи ({user_id: {phone, set_at, prev_phone, prev_set_at}}) — «Пользователи» и «Выдача ключей»
create or replace function public.admin_user_phones()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_object_agg(u.user_id, jsonb_build_object('phone', u.phone, 'set_at', u.set_at, 'prev_phone', u.prev_phone, 'prev_set_at', u.prev_set_at))
    from private.user_phone u), '{}'::jsonb);
end $$;
revoke all on function public.admin_user_phones() from public, anon;
grant execute on function public.admin_user_phones() to authenticated;

-- ---------- запрос копии: без телефона для связи — нельзя ----------
create or replace function public.secret_out_request(p_company uuid, p_kind text, p_pubkey text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_amr jsonb; v_ok boolean := false; c record; v_who text; m record; a record; v_name text;
begin
  if auth.uid() is null then raise exception 'Войдите в кабинет'; end if;
  -- пароль «Робота» 1С и вход ESEP в 1С — никому и никогда (решение Жанны 09.12.2026), проверка до всего остального
  if coalesce(p_kind, '') ~* '^onec_(robot|esep)' or coalesce(p_kind, '') ~* 'robot' then
    raise exception 'Пароль пользователя «Робот» в 1С ESEP не выдаёт никому — его знает только сервер. Вход ESEP в 1С тоже не выдаётся';
  end if;
  if p_kind is null or p_kind not in ('ecp','ecp_old','ecp_pass','esf','enbek','goszakup','egov','stat','ofd','edo','bank','mail','onec_user') then
    raise exception 'Неизвестно, что выдать — обновите страницу и выберите из списка';
  end if;
  if not public.firm_can(p_company, 'secret_out') then raise exception 'Запросить копию ключа или пароля может только владелец фирмы'; end if;
  select id, name, short_no, archived_at into c from public.companies where id = p_company;
  if c.id is null or c.archived_at is not null then raise exception 'Фирма в архиве — выдача недоступна'; end if;
  if not private.secret_out_have(p_company, p_kind) then
    raise exception 'У ESEP нет по данным кабинета: % — выберите из списка в окне запроса', private.secret_out_name(p_kind);
  end if;
  if not exists (select 1 from auth.users u where u.id = auth.uid() and u.email_confirmed_at is not null) then
    raise exception 'Почта вашей учётной записи не подтверждена — выдача недоступна. Напишите в «Мои обращения»';
  end if;
  -- телефон для связи обязателен: ESEP звонит владельцу перед выдачей (решение Жанны 10.12.2026)
  if not exists (select 1 from private.user_phone where user_id = auth.uid()) then
    raise exception 'Укажите телефон в «Профиле» — ESEP позвонит вам перед выдачей копии';
  end if;
  -- пароль кабинета введён заново не раньше 10 минут назад (защита от открытого чужого браузера)
  v_amr := auth.jwt() -> 'amr';
  if jsonb_typeof(v_amr) = 'array' then
    select exists (select 1 from jsonb_array_elements(v_amr) x
                   where x->>'method' = 'password' and (x->>'timestamp') ~ '^\d+$' and (x->>'timestamp')::bigint >= extract(epoch from now())::bigint - 600)
      into v_ok;
  end if;
  if not v_ok then raise exception 'Введите пароль кабинета ещё раз — без этого копию не запросить'; end if;
  if p_pubkey is null or length(p_pubkey) not between 640 and 840 or p_pubkey !~ '^MIICIjANBgkqhkiG9w0BAQEFAAOCAg8A[A-Za-z0-9+/=]+$' then   -- в регулярных выражениях Postgres повтор не больше 255
    raise exception 'Ключ браузера неверный — обновите страницу (Ctrl+F5) и попробуйте снова';
  end if;
  if (select count(*) from private.secret_out where requested_by = auth.uid() and requested_at > now() - interval '24 hours') >= 5 then
    raise exception 'Не больше 5 заявок в сутки — попробуйте завтра или напишите в «Мои обращения»';
  end if;
  begin
    insert into private.secret_out(company_id, kind, requested_by, pubkey, reason)
    values (p_company, p_kind, auth.uid(), p_pubkey, nullif(left(btrim(coalesce(p_reason, '')), 300), '')) returning id into v_id;
  exception when unique_violation then
    raise exception 'Уже есть открытая заявка: % — дождитесь её или отзовите', private.secret_out_name(p_kind);
  end;
  insert into public.secret_log(company_id, kind, action, user_id, note) values (p_company, p_kind, 'out_request', auth.uid(), private.secret_out_name(p_kind));
  select coalesce(nullif(btrim(p.full_name), ''), 'владелец') into v_who from public.profiles p where p.id = auth.uid();
  v_who := coalesce(nullif(private.secret_out_plain(v_who), ''), 'владелец'); v_name := private.secret_out_name(p_kind);
  c.name := private.secret_out_plain(c.name, 120);
  -- остальным участникам, кто меняет реквизиты, и другим владельцам — «если это не он, напишите» (защита от захвата учётки)
  for m in select distinct ms.user_id from public.memberships ms
            where ms.company_id = p_company and ms.user_id <> auth.uid() and public.role_can(ms.role::text, 'req_edit') loop
    perform private.secret_out_task(m.user_id, 'Владелец запросил у ESEP копию: ' || v_name || ' — ' || c.name,
      'Владелец фирмы ' || v_who || ' запросил у ESEP копию: ' || v_name || '. ESEP выдаст её только владельцу и только после звонка ему. '
      || 'Если вы не знаете об этой заявке — сразу напишите в [«Мои обращения»](#appeals). Фирма: [«Карточка фирмы»](#f-' || p_company || '/team/sout).',
      'secout:' || v_id || ':' || m.user_id);
  end loop;
  -- администраторам ESEP — подтвердить или отклонить
  for a in select user_id from public.platform_admins loop
    perform private.secret_out_task(a.user_id, 'Выдача копии: ' || v_name || ' — ' || c.name,
      'Владелец ' || v_who || ' запросил копию: ' || v_name || '. Перед подтверждением позвоните владельцу: номер для связи — в «Выдаче ключей»; если он указан или изменён недавно — звоните по телефону из договора. '
      || 'Подтвердить или отклонить: [«Управление» → «Выдача ключей»](#admin/secret-out).',
      'secout:adm:' || v_id || ':' || a.user_id);
  end loop;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;
revoke all on function public.secret_out_request(uuid, text, text, text) from public, anon;
grant execute on function public.secret_out_request(uuid, text, text, text) to authenticated;

-- ---------- «Выдача ключей»: номер для связи владельца; указан или сменён за 7 дней до заявки — phone_new («сверить с договором») ----------
create or replace function public.admin_secret_out_list(p_days int default 60)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'company_id', o.company_id, 'firm', c.name, 'bin', c.bin, 'short_no', c.short_no,
        'kind', o.kind, 'what', private.secret_out_name(o.kind), 'who', p.full_name, 'email', p.email,
        'role', (select ms.role::text from public.memberships ms where ms.company_id = o.company_id and ms.user_id = o.requested_by limit 1),
        'reason', o.reason, 'status', o.status, 'requested_at', o.requested_at, 'decided_at', o.decided_at, 'decided_by', d.full_name,
        'decide_note', o.decide_note, 'ready_at', o.ready_at, 'expires_at', o.expires_at, 'downloaded_at', o.downloaded_at,
        'error_code', o.error_code, 'error_text', o.error_text, 'tries', o.tries, 'meta', o.meta,
        'phone', up.phone, 'phone_set_at', up.set_at, 'phone_changed', up.prev_phone is not null,
        'phone_new', up.set_at > o.requested_at - interval '7 days') order by (o.status = 'wait') desc, o.requested_at desc)
      from private.secret_out o join public.companies c on c.id = o.company_id
      left join public.profiles p on p.id = o.requested_by left join public.profiles d on d.id = o.decided_by
      left join private.user_phone up on up.user_id = o.requested_by
      where o.status in ('wait','approved','taken','ready') or o.requested_at > now() - make_interval(days => greatest(1, least(coalesce(p_days, 60), 365)))), '[]'::jsonb),
    'log', coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'action', l.action, 'firm', c.name, 'kind', l.kind, 'who', p.full_name, 'note', l.note) order by l.at desc)
      from (select * from public.secret_log where action like 'out\_%' order by at desc limit 200) l
      join public.companies c on c.id = l.company_id left join public.profiles p on p.id = l.user_id), '[]'::jsonb),
    'wait', (select count(*) from private.secret_out where status = 'wait'),
    'stuck', (select count(*) from private.secret_out where status in ('approved','taken') and decided_at < now() - interval '2 hours'),
    'stuck_text', (select error_text from private.secret_out where status in ('approved','taken') and error_text is not null order by decided_at desc limit 1));
end $$;
revoke all on function public.admin_secret_out_list(int) from public, anon;
grant execute on function public.admin_secret_out_list(int) to authenticated;
