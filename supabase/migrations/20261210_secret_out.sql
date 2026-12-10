-- Выдача утерянных ключей и паролей — только владельцу фирмы, после подтверждения ESEP (карточка docs/tasks/2026-12-10-uteryannye-klyuchi.md;
-- решения Жанны 09.12 и 10.12.2026). «Обратный почтовый ящик»: браузер владельца создаёт одноразовую пару ключей RSA-OAEP 4096
-- (закрытый — неэкспортируемый, в IndexedDB этого браузера), сюда приходит только открытый ключ. Администратор ESEP подтверждает вручную
-- («Управление» → «Выдача ключей»), компьютер ESEP (ops/esep-pc/vault-outbox.ps1) достаёт секрет из хранилища и шифрует под ключ владельца,
-- сервер хранит только шифротекст до скачивания (скачать — один раз, в течение 24 ч; потом шифротекст стирается).
-- Пароль пользователя «Робот» в 1С не выдаётся никому (решение 09.12.2026); вход ESEP в 1С — тоже. «Логин 1С / Пароль 1С» записи
-- хранилища — вход самого клиента, выдаётся (ответ Жанны 10.12.2026, п. 1). По ЭЦП — текущий ключ или прежние из архива (п. 2).
-- Без задержки — сразу после подтверждения (п. 3). Секретов в журнале и в задачах нет.

-- ---------- заявки ----------
create table if not exists private.secret_out (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  kind text not null check (kind in ('ecp','ecp_old','ecp_pass','esf','enbek','goszakup','egov','stat','ofd','edo','bank','mail','onec_user')),
  requested_by uuid not null, requested_at timestamptz not null default now(),
  pubkey text not null,                       -- SPKI RSA-OAEP 4096, base64; браузер владельца
  reason text,
  status text not null default 'wait' check (status in ('wait','approved','taken','ready','downloaded','rejected','expired','error','cancelled')),
  decided_by uuid, decided_at timestamptz, decide_note text,
  env jsonb,                                  -- {v:1, ek, iv, ct} — шифротекст под ключ владельца; null после скачивания / срока / отзыва
  meta jsonb not null default '{}'::jsonb,    -- без секретов: сколько файлов, имена файлов, «прежний ключ»
  tries int not null default 0, taken_at timestamptz,
  ready_at timestamptz, expires_at timestamptz, downloaded_at timestamptz,
  error_code text, error_text text, closed_at timestamptz
);
-- на фирму и вид — одна открытая заявка
create unique index if not exists secret_out_one_open on private.secret_out(company_id, kind) where status in ('wait','approved','taken','ready');
create index if not exists secret_out_status on private.secret_out(status, requested_at);
create index if not exists secret_out_user on private.secret_out(requested_by, requested_at);
alter table private.secret_out enable row level security;
revoke all on private.secret_out from public, anon, authenticated;

-- ---------- журнал: действия выдачи ----------
do $$ begin
  alter table public.secret_log drop constraint if exists secret_log_action_check;
  alter table public.secret_log add constraint secret_log_action_check check (action in ('upload','accepted','error','replaced','expired_wait','check_try',
    'out_request','out_approved','out_rejected','out_ready','out_downloaded','out_expired','out_cancelled','out_error'));
exception when others then raise notice 'secret_log_action_check не пересоздан: %', sqlerrm;
end $$;

-- ---------- право «запросить копию» — только владелец (role_rights: одна матрица прав; дописываем ключ, остальное не трогаем) ----------
do $$ declare d text;
begin
  select pg_get_functiondef('public.role_rights()'::regprocedure) into d;
  if position('''secret_out''' in d) = 0 then
    if position('''pay'',' in d) = 0 then raise exception 'role_rights: строка ''pay'' не найдена — право secret_out добавить вручную'; end if;
    execute replace(d, '''pay'',', '''secret_out'', jsonb_build_array(''owner''),' || chr(10) || '    ''pay'',');
  end if;
end $$;

-- срок скачивания после готовности, часов (ответ Жанны 10.12.2026: 24 ч); на тесте можно сократить для проверки «Истекла»
insert into private.settings(k, v) select 'secret_out_hours', '24' where not exists (select 1 from private.settings where k = 'secret_out_hours');

-- ---------- названия видов (как в кабинете) ----------
create or replace function private.secret_out_name(p_kind text)
returns text language sql immutable set search_path = '' as $$
  select case p_kind
    when 'ecp' then 'ключ ЭЦП (файл и пароль)'
    when 'ecp_old' then 'прежние ключи ЭЦП из архива ESEP'
    when 'ecp_pass' then 'пароль ЭЦП'
    when 'esf' then 'пароль ИС ЭСФ' when 'enbek' then 'пароль Енбек' when 'goszakup' then 'пароль Госзакуп'
    when 'egov' then 'пароль eGov' when 'stat' then 'пароль Статистика' when 'ofd' then 'пароль ОФД' when 'edo' then 'пароль ЭДО'
    when 'bank' then 'пароль интернет-банка' when 'mail' then 'пароль почты фирмы'
    when 'onec_user' then 'логин и пароль 1С (вход фирмы)'
    else p_kind end;
$$;

-- текст из профиля / названия фирмы в задаче — без ссылок: в задачах [текст](#адрес) и https://… кликабельны (замечания контролёра 10.12.2026, круги 1–2).
-- Порядок важен: сначала управляющие и невидимые знаки и []()<> (иначе «h<>ttps://», «htt()ps://» склеиваются в ссылку), потом до неизменности —
-- всё с «:/», «www.» и голые домены (.kz, .ru, .com …), в конце — пробелы и обрезка.
create or replace function private.secret_out_plain(p text, p_max int default 80)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := coalesce(p, ''); w text;
begin
  v := regexp_replace(v, '[\u0000-\u001F\u007F-\u009F\u2028\u2029]', ' ', 'g');
  v := regexp_replace(v, '[\u00AD\u034F\u061C\u115F\u1160\u17B4\u17B5\u180E\u200B-\u200F\u202A-\u202E\u2060-\u206F\u3164\uFE00-\uFE0F\uFEFF\uFFA0]', '', 'g');
  v := regexp_replace(v, '[][()<>]', '', 'g');
  loop
    w := v;
    v := regexp_replace(v, '\S*:/\S*|\S*www\.\S*|\S+\.(kz|ru|com|net|org|io|app|xyz|me|info|рф|қаз)\M\S*', '', 'gi');
    exit when v = w;
  end loop;
  return left(btrim(regexp_replace(v, '\s+', ' ', 'g')), greatest(1, p_max));
end $$;
revoke all on function private.secret_out_plain(text, int) from public, anon, authenticated;

-- закрыть задачи администраторов «подтвердить или отклонить» (задачи участников «владелец запросил» остаются — их закрывают сами)
create or replace function private.secret_out_close_tasks(p_id uuid)
returns void language sql security definer set search_path = '' as $$
  update public.user_tasks set status = 'done', done_at = now()
   where status <> 'done' and auto_key like 'secout:adm:' || p_id || ':%';
$$;
revoke all on function private.secret_out_close_tasks(uuid) from public, anon, authenticated;

-- задача одному пользователю (без секретов); повтор с тем же ключом не создаёт вторую
create or replace function private.secret_out_task(p_user uuid, p_title text, p_body text, p_key text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null or exists (select 1 from public.user_tasks where auto_key = p_key) then return; end if;
  insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
  values (left(p_title, 200), p_body, p_user, p_user, (now() at time zone 'Asia/Almaty')::date, false, p_key);
end $$;
revoke all on function private.secret_out_task(uuid, text, text, text) from public, anon, authenticated;

-- есть ли у ESEP этот вид по данным кабинета — те же правила, что окно запроса (soAvail в кабинете; решения 10.12.2026):
-- ключ ЭЦП — принят из кабинета (ok / check) или прежний ключ ESEP; прежние ключи — была замена или есть прежний ключ ESEP;
-- пароль портала — принят и есть маска; вход в 1С — у фирмы указан адрес 1С
create or replace function private.secret_out_have(p_company uuid, p_kind text)
returns boolean language sql stable security definer set search_path = '' as $$
  select case
    when p_kind in ('ecp','ecp_pass') then exists (select 1 from public.firm_secrets s where s.company_id = p_company and s.kind = 'ecp' and s.status in ('ok','check'))
                                        or coalesce(private.ecp_legacy(p_company), false)
    when p_kind = 'ecp_old' then exists (select 1 from public.firm_secrets s where s.company_id = p_company and s.kind = 'ecp' and (s.replaced_at is not null or s.prev->'file' is not null))
                                  or coalesce(private.ecp_legacy(p_company), false)
    when p_kind = 'onec_user' then exists (select 1 from public.companies c where c.id = p_company and coalesce(btrim(c.onec_url), '') <> '')
    else exists (select 1 from public.firm_secrets s where s.company_id = p_company and s.kind = p_kind and s.status = 'ok' and s.mask is not null)
  end;
$$;
revoke all on function private.secret_out_have(uuid, text) from public, anon, authenticated;

-- ---------- запрос владельца ----------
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
      || 'Если вы не знаете об этой заявке — сразу напишите в [«Мои обращения»](#appeals). Фирма: [«Настройки фирмы»](#f-' || p_company || '/team/sout).',
      'secout:' || v_id || ':' || m.user_id);
  end loop;
  -- администраторам ESEP — подтвердить или отклонить
  for a in select user_id from public.platform_admins loop
    perform private.secret_out_task(a.user_id, 'Выдача копии: ' || v_name || ' — ' || c.name,
      'Владелец ' || v_who || ' запросил копию: ' || v_name || '. Перед подтверждением позвоните владельцу по телефону из договора (не из кабинета). '
      || 'Подтвердить или отклонить: [«Управление» → «Выдача ключей»](#admin/secret-out).',
      'secout:adm:' || v_id || ':' || a.user_id);
  end loop;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;
revoke all on function public.secret_out_request(uuid, text, text, text) from public, anon;
grant execute on function public.secret_out_request(uuid, text, text, text) to authenticated;

-- ---------- заявки фирмы: владельцу и тем, кто меняет реквизиты (без шифротекста и ключа браузера) ----------
create or replace function public.secret_out_mine(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not (public.firm_can(p_company, 'secret_out') or public.firm_can(p_company, 'req_edit')) then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'kind', o.kind, 'name', private.secret_out_name(o.kind), 'status', o.status,
      'mine', o.requested_by = auth.uid(), 'who', p.full_name, 'requested_at', o.requested_at, 'decided_at', o.decided_at,
      'decide_note', case when o.status = 'rejected' then o.decide_note end, 'ready_at', o.ready_at, 'expires_at', o.expires_at,
      'downloaded_at', o.downloaded_at, 'error_text', case when o.status = 'error' then o.error_text end, 'meta', o.meta) order by o.requested_at desc)
    from private.secret_out o left join public.profiles p on p.id = o.requested_by
    where o.company_id = p_company and (o.status in ('wait','approved','taken','ready') or o.requested_at > now() - interval '30 days')), '[]'::jsonb);
end $$;
revoke all on function public.secret_out_mine(uuid) from public, anon;
grant execute on function public.secret_out_mine(uuid) to authenticated;

-- ---------- отозвать свою заявку (пока не скачано) ----------
create or replace function public.secret_out_cancel(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_out;
begin
  select * into r from private.secret_out where id = p_id for update;
  if r.id is null or r.requested_by is distinct from auth.uid() then raise exception 'Заявка не найдена'; end if;
  if r.status not in ('wait','approved','taken','ready') then raise exception 'Заявка уже закрыта'; end if;
  update private.secret_out set status = 'cancelled', env = null, closed_at = now() where id = p_id;
  insert into public.secret_log(company_id, kind, action, user_id, note) values (r.company_id, r.kind, 'out_cancelled', auth.uid(), private.secret_out_name(r.kind));
  perform private.secret_out_close_tasks(p_id);
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.secret_out_cancel(uuid) from public, anon;
grant execute on function public.secret_out_cancel(uuid) to authenticated;

-- ---------- скачать: только автор заявки, только готовое и не истёкшее; шифротекст стирается в той же транзакции ----------
create or replace function public.secret_out_fetch(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_out;
begin
  select * into r from private.secret_out where id = p_id for update;
  if r.id is null or r.requested_by is distinct from auth.uid() then raise exception 'Заявка не найдена'; end if;
  if r.status = 'downloaded' then raise exception 'Уже скачано — повторно скачать нельзя. Нужна ещё копия — запросите заново'; end if;
  if r.status <> 'ready' then raise exception 'Копия ещё не готова или заявка закрыта'; end if;
  if not public.firm_can(r.company_id, 'secret_out') then raise exception 'Скачать копию может только владелец фирмы'; end if;
  if r.expires_at is not null and r.expires_at < now() or r.env is null then
    update private.secret_out set status = 'expired', env = null, closed_at = now() where id = p_id;
    insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, 'out_expired', private.secret_out_name(r.kind));
    return jsonb_build_object('ok', false, 'error', 'Срок скачивания истёк — запросите заново');
  end if;
  update private.secret_out set status = 'downloaded', env = null, downloaded_at = now(), closed_at = now() where id = p_id;
  insert into public.secret_log(company_id, kind, action, user_id, note) values (r.company_id, r.kind, 'out_downloaded', auth.uid(), private.secret_out_name(r.kind));
  perform private.secret_out_close_tasks(p_id);
  return jsonb_build_object('ok', true, 'env', r.env, 'kind', r.kind, 'company_id', r.company_id, 'meta', r.meta);
end $$;
revoke all on function public.secret_out_fetch(uuid) from public, anon;
grant execute on function public.secret_out_fetch(uuid) to authenticated;

-- ---------- «Требует решения»: копия готова — скачать до … (только автору заявки) ----------
create or replace function public.my_secret_out()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'company_id', o.company_id, 'name', c.name, 'kind', o.kind, 'what', private.secret_out_name(o.kind),
      'expires_at', o.expires_at) order by o.ready_at), '[]'::jsonb)
  from private.secret_out o join public.companies c on c.id = o.company_id and c.archived_at is null
  where o.requested_by = auth.uid() and o.status = 'ready' and (o.expires_at is null or o.expires_at > now());
$$;
revoke all on function public.my_secret_out() from public, anon;
grant execute on function public.my_secret_out() to authenticated;

-- ---------- «Управление» → «Выдача ключей» (только администратор ESEP; секретов нет) ----------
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
        'error_code', o.error_code, 'error_text', o.error_text, 'tries', o.tries, 'meta', o.meta) order by (o.status = 'wait') desc, o.requested_at desc)
      from private.secret_out o join public.companies c on c.id = o.company_id
      left join public.profiles p on p.id = o.requested_by left join public.profiles d on d.id = o.decided_by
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

create or replace function public.admin_secret_out_decide(p_id uuid, p_ok boolean, p_note text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_out; v_note text := nullif(left(btrim(coalesce(p_note, '')), 300), ''); c record;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select * into r from private.secret_out where id = p_id for update;
  if r.id is null then raise exception 'Заявка не найдена'; end if;
  if r.status <> 'wait' then raise exception 'Заявка уже решена'; end if;
  select id, private.secret_out_plain(name, 120) as name, archived_at into c from public.companies where id = r.company_id;
  if coalesce(p_ok, false) then
    -- автор всё ещё владелец этой фирмы, фирма не в архиве
    if not exists (select 1 from public.memberships ms where ms.company_id = r.company_id and ms.user_id = r.requested_by and public.role_can(ms.role::text, 'secret_out')) then
      raise exception 'Автор заявки больше не владелец этой фирмы — подтвердить нельзя, отклоните';
    end if;
    if c.archived_at is not null then raise exception 'Фирма в архиве — подтвердить нельзя, отклоните'; end if;
    update private.secret_out set status = 'approved', decided_by = auth.uid(), decided_at = now(), decide_note = v_note where id = p_id;
    insert into public.secret_log(company_id, kind, action, user_id, note) values (r.company_id, r.kind, 'out_approved', auth.uid(), private.secret_out_name(r.kind));
  else
    if v_note is null or char_length(v_note) < 3 then raise exception 'Напишите причину отказа — её увидит владелец'; end if;
    update private.secret_out set status = 'rejected', decided_by = auth.uid(), decided_at = now(), decide_note = v_note, env = null, closed_at = now() where id = p_id;
    insert into public.secret_log(company_id, kind, action, user_id, note) values (r.company_id, r.kind, 'out_rejected', auth.uid(), left(private.secret_out_name(r.kind) || ': ' || v_note, 400));
    perform private.secret_out_task(r.requested_by, 'ESEP отклонил выдачу копии: ' || private.secret_out_name(r.kind) || ' — ' || c.name,
      'Причина: ' || private.secret_out_plain(v_note, 300) || '. Вопросы — в [«Мои обращения»](#appeals). Фирма: [«Настройки фирмы»](#f-' || r.company_id || '/team/sout).',
      'secout:' || p_id || ':' || r.requested_by || ':rejected');
  end if;
  perform private.secret_out_close_tasks(p_id);
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.admin_secret_out_decide(uuid, boolean, text) from public, anon;
grant execute on function public.admin_secret_out_decide(uuid, boolean, text) to authenticated;

-- ---------- компьютер ESEP (robot-api, ключ почтового ящика; только service role) ----------
-- выдать подтверждённые: approved и взятые, но без ответа 15 минут
create or replace function public.secret_out_take(p_limit int default 10)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with t as (
    select o.id from private.secret_out o
    where o.status = 'approved' or (o.status = 'taken' and o.taken_at < now() - interval '15 minutes')
    order by o.decided_at limit greatest(1, least(coalesce(p_limit, 10), 50)) for update skip locked
  ), u as (
    update private.secret_out o set status = 'taken', taken_at = now(), tries = o.tries + 1 from t where o.id = t.id
    returning o.id, o.company_id, o.kind, o.pubkey, o.decided_at
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'company_id', u.company_id, 'bin', c.bin, 'short_no', c.short_no,
      'kind', u.kind, 'pubkey', u.pubkey) order by u.decided_at), '[]'::jsonb)
    into v from u join public.companies c on c.id = u.company_id;
  return v;
end $$;

-- готово: шифротекст под ключ владельца; meta — только несекретное
create or replace function public.secret_out_done(p_id uuid, p_env jsonb, p_meta jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_out; v_h int; v_meta jsonb := '{}'::jsonb;
begin
  select * into r from private.secret_out where id = p_id for update;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'Заявка не найдена'); end if;
  if r.status not in ('approved','taken') then return jsonb_build_object('ok', false, 'error', 'Заявка уже обработана: ' || r.status); end if;
  if p_env is null or jsonb_typeof(p_env) <> 'object' or (p_env->>'v') is distinct from '1'
     or length(coalesce(p_env->>'ek', '')) < 600 or coalesce(p_env->>'ek', '') !~ '^[A-Za-z0-9+/=]+$' or coalesce(p_env->>'iv', '') !~ '^[A-Za-z0-9+/=]{16}$'
     or coalesce(p_env->>'ct', '') !~ '^[A-Za-z0-9+/=]{24,}$' then
    return jsonb_build_object('ok', false, 'error', 'Конверт неверного вида');
  end if;
  if length(p_env::text) > 700000 then return jsonb_build_object('ok', false, 'error', 'Конверт слишком большой'); end if;
  if p_meta is not null and jsonb_typeof(p_meta) = 'object' then
    if jsonb_typeof(p_meta->'files') = 'number' then v_meta := v_meta || jsonb_build_object('files', least(greatest((p_meta->>'files')::numeric::int, 0), 50)); end if;
    if jsonb_typeof(p_meta->'legacy') = 'boolean' then v_meta := v_meta || jsonb_build_object('legacy', p_meta->'legacy'); end if;
    if jsonb_typeof(p_meta->'names') = 'array' then
      v_meta := v_meta || jsonb_build_object('names', (select coalesce(jsonb_agg(left(x, 120)), '[]'::jsonb) from (select jsonb_array_elements_text(p_meta->'names') x limit 20) s));
    end if;
  end if;
  select coalesce(nullif(v, '')::int, 24) into v_h from private.settings where k = 'secret_out_hours';
  v_h := greatest(1, least(coalesce(v_h, 24), 168));
  -- только известные поля конверта (лишнее — например, пароль открытым текстом — не сохраняется)
  update private.secret_out set status = 'ready', env = jsonb_build_object('v', '1', 'ek', p_env->>'ek', 'iv', p_env->>'iv', 'ct', p_env->>'ct'), meta = v_meta, ready_at = now(), expires_at = now() + make_interval(hours => v_h),
    error_code = null, error_text = null where id = p_id;
  insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, 'out_ready', private.secret_out_name(r.kind));
  return jsonb_build_object('ok', true, 'company_id', r.company_id, 'kind', r.kind, 'expires_at', now() + make_interval(hours => v_h));
end $$;

-- не выдано: окончательные причины — заявка закрыта, владельцу текст; временные — снова ждёт компьютера ESEP
create or replace function public.secret_out_error(p_id uuid, p_code text, p_text text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r private.secret_out; v_final boolean; v_msg text; c record;
begin
  select * into r from private.secret_out where id = p_id for update;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'Заявка не найдена'); end if;
  if r.status not in ('approved','taken') then return jsonb_build_object('ok', false, 'error', 'Заявка уже обработана: ' || r.status); end if;
  v_final := coalesce(p_code, '') in ('not_found_vault','no_file','bad_pubkey','refused','too_big');
  if v_final then
    v_msg := case p_code
      when 'not_found_vault' then 'в хранилище ESEP нет: ' || private.secret_out_name(r.kind)
      when 'no_file' then 'в хранилище ESEP нет файла ключа ЭЦП этой фирмы'
      when 'bad_pubkey' then 'ключ браузера не подошёл — отзовите заявку и запросите заново'
      when 'refused' then 'это ESEP не выдаёт (например, вход «Робота» ESEP в 1С)'   -- общий текст: подробности — в журнале компьютера ESEP
      else 'файлов слишком много для одной выдачи — напишите в «Мои обращения»' end;
    update private.secret_out set status = 'error', env = null, error_code = p_code, error_text = v_msg, closed_at = now() where id = p_id;
    insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, 'out_error', p_code);
    select private.secret_out_plain(name, 120) as name into c from public.companies where id = r.company_id;
    perform private.secret_out_task(r.requested_by, 'Копию выдать не удалось: ' || private.secret_out_name(r.kind) || ' — ' || c.name,
      'Причина: ' || v_msg || '. Вопросы — в [«Мои обращения»](#appeals). Фирма: [«Настройки фирмы»](#f-' || r.company_id || '/team/sout).',
      'secout:' || p_id || ':' || r.requested_by || ':error');
  else
    update private.secret_out set status = 'approved', taken_at = null, error_code = coalesce(nullif(p_code, ''), 'temp'),
      error_text = left(coalesce(p_text, ''), 500) where id = p_id;
  end if;
  return jsonb_build_object('ok', true, 'final', v_final);
end $$;

revoke all on function public.secret_out_take(int) from public, anon, authenticated;
revoke all on function public.secret_out_done(uuid, jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.secret_out_error(uuid, text, text) from public, anon, authenticated;
grant execute on function public.secret_out_take(int) to service_role;
grant execute on function public.secret_out_done(uuid, jsonb, jsonb) to service_role;
grant execute on function public.secret_out_error(uuid, text, text) to service_role;

-- ---------- раз в 10 минут: сроки ----------
-- заявка без решения 3 дня — «Истекла»; готовая и не скачанная до expires_at — «Истекла», шифротекст стёрт
create or replace function private.secret_out_tick()
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select o.id, o.company_id, o.kind, o.status, o.requested_by, c.name from private.secret_out o join public.companies c on c.id = o.company_id
            where (o.status = 'wait' and o.requested_at < now() - interval '3 days')
               or (o.status = 'ready' and o.expires_at < now())
               or (o.status in ('approved','taken') and o.decided_at < now() - interval '3 days') loop
    update private.secret_out set status = 'expired', env = null, closed_at = now() where id = r.id;
    insert into public.secret_log(company_id, kind, action, note) values (r.company_id, r.kind, 'out_expired', private.secret_out_name(r.kind));
    perform private.secret_out_close_tasks(r.id);
    -- подтверждено, но компьютер ESEP так и не выдал за 3 дня — владельцу сообщение (замечание контролёра 10.12.2026)
    if r.status in ('approved','taken') then
      perform private.secret_out_task(r.requested_by, 'Копию выдать не удалось: ' || private.secret_out_name(r.kind) || ' — ' || private.secret_out_plain(r.name, 120),
        'ESEP подтвердил заявку, но не смог подготовить копию за 3 дня. Запросите заново или напишите в [«Мои обращения»](#appeals). Фирма: [«Настройки фирмы»](#f-' || r.company_id || '/team/sout).',
        'secout:' || r.id || ':' || r.requested_by || ':expired');
    end if;
  end loop;
end $$;
revoke all on function private.secret_out_tick() from public, anon, authenticated;

do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') and not exists (select 1 from cron.job where jobname = 'secret-out-tick') then
    perform cron.schedule('secret-out-tick', '*/10 * * * *', 'select private.secret_out_tick()');
  end if;
end $$;
