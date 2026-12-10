-- Выдача копии ключа/пароля: вместо звонка — кодовое слово (решение Жанны 10.12.2026 21:51; карточка docs/tasks/2026-12-10-uteryannye-klyuchi-melochi.md).
-- При заявке сервер придумывает короткое слово («ЛИСА-48»: простое слово без букв, похожих на цифры (З, Ч, О, Б) и без Й/Ё/Щ/Ъ/Ь/Ы/Э + 2 цифры без 0/1/6), хранит в заявке.
-- Владелец видит его у своей заявки и отправляет ESEP с телефона из договора (WhatsApp); администратор сверяет слово и номер в «Выдаче ключей».
-- Слово видят только заявитель (secret_out_mine, пока ждёт подтверждения) и администратор (admin_secret_out_list); в задачи участникам и в журналы не пишется.
-- Имя файла — после 20261210_zz_* (порядок LC_ALL=C), поэтому здесь итоговые тексты: «Карточка фирмы», ссылка #f-<id>/team/sout, проверка телефона из 20261210_telefon.sql.

alter table private.secret_out add column if not exists code text;

create or replace function private.secret_out_code()
returns text language plpgsql volatile set search_path = '' as $$
declare
  w text[] := array['ЛИСА','ЛУНА','РЕКА','ЛАМПА','САД','ПАРК','ТРАВА','КНИГА','ГРУША','ТИГР','ЛЕС','ФЛАГ','ПАРУС','ЛУК','КЕДР','ВЕТЕР','КАША','ЛИЛИЯ','ПЕСНЯ','ТЕМА','КЛЕН','ПЛЯЖ','ГРИФ','ЛЕНТА','ЛИСТ','ИРИС','ПЕРЕЦ','КРЕМ','ТЕНТ','ЛЕВ','ЖИРАФ','КИТ','ЛИФТ','ФИНИК','ЯХТА','МАЯК','ХРАМ','ШАРФ','ПЕНАЛ','ТАНК','ШЛЯПА','УЖИН','ПИНГВИН','ДЖИП','ПЛАН','ЛИНИЯ','КАПЛЯ','ВИЛКА','НАРЦИСС'];
  d text := '2345789'; b bytea := uuid_send(gen_random_uuid());
begin
  return w[1 + (get_byte(b, 0) * 256 + get_byte(b, 1)) % array_length(w, 1)] || '-'
      || substr(d, 1 + get_byte(b, 2) % 7, 1) || substr(d, 1 + get_byte(b, 3) % 7, 1);
end $$;
revoke all on function private.secret_out_code() from public, anon, authenticated;

create or replace function public.secret_out_request(p_company uuid, p_kind text, p_pubkey text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_code text; v_id uuid; v_amr jsonb; v_ok boolean := false; c record; v_who text; m record; a record; v_name text;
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
  -- телефон для связи обязателен: по нему ESEP сверяет заявку (решение Жанны 10.12.2026)
  if not exists (select 1 from private.user_phone where user_id = auth.uid()) then
    raise exception 'Укажите телефон в «Профиле» — по нему ESEP сверит заявку перед выдачей копии';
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
    v_code := private.secret_out_code();
    insert into private.secret_out(company_id, kind, requested_by, pubkey, reason, code)
    values (p_company, p_kind, auth.uid(), p_pubkey, nullif(left(btrim(coalesce(p_reason, '')), 300), ''), v_code) returning id into v_id;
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
      'Владелец фирмы ' || v_who || ' запросил у ESEP копию: ' || v_name || '. ESEP выдаст её только владельцу и только после подтверждения с его телефона из договора. '
      || 'Если вы не знаете об этой заявке — сразу напишите в [«Мои обращения»](#appeals). Фирма: [«Карточка фирмы»](#f-' || p_company || '/team/sout).',
      'secout:' || v_id || ':' || m.user_id);
  end loop;
  -- администраторам ESEP — подтвердить или отклонить
  for a in select user_id from public.platform_admins loop
    perform private.secret_out_task(a.user_id, 'Выдача копии: ' || v_name || ' — ' || c.name,
      'Владелец ' || v_who || ' запросил копию: ' || v_name || '. Владелец пришлёт ESEP кодовое слово с телефона из договора (в WhatsApp) — сверьте слово и номер в «Выдаче ключей» и только тогда подтвердите. '
      || 'Подтвердить или отклонить: [«Управление» → «Выдача ключей»](#admin/secret-out).',
      'secout:adm:' || v_id || ':' || a.user_id);
  end loop;
  return jsonb_build_object('ok', true, 'id', v_id, 'code', v_code);   -- слово — только заявителю (в задачи участникам и в журнал не пишем)
end $$;
revoke all on function public.secret_out_request(uuid, text, text, text) from public, anon;
grant execute on function public.secret_out_request(uuid, text, text, text) to authenticated;


create or replace function public.secret_out_mine(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not (public.firm_can(p_company, 'secret_out') or public.firm_can(p_company, 'req_edit')) then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'kind', o.kind, 'name', private.secret_out_name(o.kind), 'status', o.status,
      'mine', o.requested_by = auth.uid(), 'code', case when o.requested_by = auth.uid() and o.status = 'wait' then o.code end, 'who', p.full_name, 'requested_at', o.requested_at, 'decided_at', o.decided_at,
      'decide_note', case when o.status = 'rejected' then o.decide_note end, 'ready_at', o.ready_at, 'expires_at', o.expires_at,
      'downloaded_at', o.downloaded_at, 'error_text', case when o.status = 'error' then o.error_text end, 'meta', o.meta) order by o.requested_at desc)
    from private.secret_out o left join public.profiles p on p.id = o.requested_by
    where o.company_id = p_company and (o.status in ('wait','approved','taken','ready') or o.requested_at > now() - interval '30 days')), '[]'::jsonb);
end $$;
revoke all on function public.secret_out_mine(uuid) from public, anon;
grant execute on function public.secret_out_mine(uuid) to authenticated;


create or replace function public.admin_secret_out_list(p_days int default 60)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'company_id', o.company_id, 'firm', c.name, 'bin', c.bin, 'short_no', c.short_no,
        'kind', o.kind, 'what', private.secret_out_name(o.kind), 'who', p.full_name, 'email', p.email,
        'role', (select ms.role::text from public.memberships ms where ms.company_id = o.company_id and ms.user_id = o.requested_by limit 1),
        'reason', o.reason, 'code', o.code, 'status', o.status, 'requested_at', o.requested_at, 'decided_at', o.decided_at, 'decided_by', d.full_name,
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
