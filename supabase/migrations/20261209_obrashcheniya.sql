-- Обращения в ESEP, этап 1 (карточка docs/tasks/2026-12-09-forma-obrashcheniy.md):
-- анкета 4 видов, номер обращения, ответ и статус для автора («Мои обращения», #appeals), дубли по точной подписи,
-- вложения в приватном бакете fb-files, запись только через rpc с лимитами. Повторный запуск безопасен.

-- ===== 1. Права: anon — ничего; authenticated — только чтение (RLS: своё / администратор), запись — функциями ниже =====
-- (до этого у anon были все права на таблицу, у authenticated — INSERT/DELETE/TRUNCATE; держала только RLS, а TRUNCATE RLS не держит)
alter table public.feedback enable row level security;
revoke all on public.feedback from anon;
revoke all on public.feedback from authenticated;
grant select on public.feedback to authenticated;
grant all on public.feedback to service_role;
-- старые политики «author creates» / «admin updates» остаются, но без прав INSERT/UPDATE не действуют

-- ===== 2. Новые столбцы =====
create sequence if not exists public.feedback_no_seq;
alter table public.feedback add column if not exists no bigint;
alter table public.feedback add column if not exists answers jsonb;        -- [{k, l, v}] — поля анкеты (k — ключ, l — подпись, v — ответ); уточнения автора — k='more'
alter table public.feedback add column if not exists page text;            -- адрес после # (страница, где написано)
alter table public.feedback add column if not exists app_ver text;         -- версия кабинета
alter table public.feedback add column if not exists meta jsonb;           -- браузер, экран, ошибки кабинета, формат файла (без токенов, почты, телефонов)
alter table public.feedback add column if not exists urgency text;
alter table public.feedback add column if not exists sig text;             -- подпись для дублей (file:… / err:…)
alter table public.feedback add column if not exists parent_id uuid references public.feedback(id) on delete set null;
alter table public.feedback add column if not exists votes integer not null default 1;
alter table public.feedback add column if not exists answer text;          -- ответ ESEP автору
alter table public.feedback add column if not exists answered_at timestamptz;
alter table public.feedback add column if not exists done_ver text;        -- «Сделано в версии …»
alter table public.feedback add column if not exists changed_at timestamptz;   -- когда ESEP поменял статус или ответ (для счётчика у автора)
alter table public.feedback add column if not exists user_seen_at timestamptz; -- когда автор последний раз открыл «Мои обращения»
alter table public.feedback add column if not exists team_card text;
alter table public.feedback add column if not exists closed_at timestamptz;
alter table public.feedback add column if not exists sample_done_at timestamptz;  -- «Образец разобран» (вид «Не распознан файл»)
alter table public.feedback add column if not exists auto boolean not null default false;  -- запись поставил сам кабинет (файл не прочитан), без анкеты
alter table public.feedback add column if not exists withdrawn_at timestamptz;     -- автор отозвал обращение (решение Жанны 09.12.2026)
alter table public.feedback add column if not exists withdraw_reason text;         -- self — нашёл причину сам, mistake — по ошибке, other — другое (+ текст)

alter table public.feedback alter column no set default nextval('public.feedback_no_seq');
alter sequence public.feedback_no_seq owned by public.feedback.no;
do $$ declare r record; begin
  for r in select id from public.feedback where no is null order by created_at loop
    update public.feedback set no = nextval('public.feedback_no_seq') where id = r.id;
  end loop;
end $$;
create unique index if not exists feedback_no_idx on public.feedback(no);
create index if not exists feedback_user_idx on public.feedback(user_id, created_at desc);
create index if not exists feedback_sig_idx on public.feedback(sig) where sig is not null;
create index if not exists feedback_parent_idx on public.feedback(parent_id) where parent_id is not null;

alter table public.feedback drop constraint if exists feedback_kind_check;
alter table public.feedback add constraint feedback_kind_check check (kind in ('idea', 'complaint', 'request', 'file', 'question'));
alter table public.feedback drop constraint if exists feedback_status_check;
alter table public.feedback add constraint feedback_status_check check (status in ('new', 'in_work', 'need_info', 'done', 'rejected', 'withdrawn'));
alter table public.feedback drop constraint if exists feedback_urgency_check;
alter table public.feedback add constraint feedback_urgency_check check (urgency is null or urgency in ('low', 'month', 'blocks', 'cant'));

-- ===== 3. Вложения =====
create table if not exists public.feedback_files (
  id uuid primary key default gen_random_uuid(),
  feedback_id uuid not null references public.feedback(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  path text not null unique,                        -- fb-files/<user_id>/<feedback_id>/<n>.<ext>
  kind text not null check (kind in ('shot', 'file')),
  name text not null,
  size bigint not null,
  mime text not null,
  sha256 text,
  created_at timestamptz not null default now()
);
create index if not exists feedback_files_fb_idx on public.feedback_files(feedback_id);
create index if not exists feedback_files_sha_idx on public.feedback_files(user_id, sha256) where sha256 is not null;
alter table public.feedback_files enable row level security;
revoke all on public.feedback_files from anon, authenticated;
grant select on public.feedback_files to authenticated;
grant all on public.feedback_files to service_role;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'feedback_files' and policyname = 'feedback_files: author or admin reads') then
    create policy "feedback_files: author or admin reads" on public.feedback_files for select to authenticated
      using (user_id = (select auth.uid()) or private.is_admin());
  end if;
end $$;

-- бакет fb-files: закрытый, до 15 МБ, только документы и JPEG (скриншоты кабинет перерисовывает в JPEG; без PNG/WebP, HTML, SVG, ZIP, EXE)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fb-files', 'fb-files', false, 15728640, array['application/pdf', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'application/vnd.ms-excel',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document', 'text/plain', 'text/csv', 'image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = 15728640, allowed_mime_types = excluded.allowed_mime_types;

-- путь <user_id>/<feedback_id>/<имя>: писать — только в своё незакрытое обращение; лимиты считаются по самим объектам бакета (не по feedback_files —
-- туда строка попадает только после fb_attach): не больше 8 объектов на обращение, 60 в сутки и 200 МБ в месяц на пользователя; имя — <буквы/цифры>.<расширение из списка>.
-- Размер одного объекта ≤ 15 МБ держит file_size_limit бакета. Читать — автор или администратор.
create or replace function public.fb_file_path_ok(p_name text, p_write boolean)
 returns boolean language plpgsql stable security definer set search_path = '' as $function$
declare v_user uuid; v_fb uuid; v_st text; v_owner uuid;
begin
  begin v_user := split_part(p_name, '/', 1)::uuid; v_fb := split_part(p_name, '/', 2)::uuid; exception when others then return false; end;
  if split_part(p_name, '/', 3) = '' or split_part(p_name, '/', 4) <> '' then return false; end if;
  if not p_write then return v_user = (select auth.uid()) or private.is_admin(); end if;
  if v_user is distinct from (select auth.uid()) then return false; end if;
  select status, user_id into v_st, v_owner from public.feedback where id = v_fb;
  if v_owner is distinct from v_user or v_st in ('done', 'rejected', 'withdrawn') then return false; end if;
  if lower(split_part(p_name, '/', 3)) !~ '^[a-z0-9_-]{1,60}\.(jpg|pdf|xlsx|xls|docx|txt|csv)$' then return false; end if;
  if (select count(*) from storage.objects where bucket_id = 'fb-files' and name like v_user::text || '/' || v_fb::text || '/%') >= 8 then return false; end if;
  if (select count(*) from storage.objects where bucket_id = 'fb-files' and name like v_user::text || '/%' and created_at > now() - interval '1 day') >= 60 then return false; end if;
  -- месячная квота: уже загруженное + запас на этот файл (до 15 МБ) не больше 200 МБ
  return (select coalesce(sum(coalesce((metadata ->> 'size')::bigint, 15728640)), 0) from storage.objects
           where bucket_id = 'fb-files' and name like v_user::text || '/%' and created_at > date_trunc('month', now())) + 15728640 <= 200 * 1024 * 1024;
end $function$;
revoke all on function public.fb_file_path_ok(text, boolean) from public, anon;
grant execute on function public.fb_file_path_ok(text, boolean) to authenticated, service_role;

do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'fb_files_insert') then
    create policy fb_files_insert on storage.objects for insert to authenticated
      with check (bucket_id = 'fb-files' and public.fb_file_path_ok(name, true));
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'fb_files_select') then
    create policy fb_files_select on storage.objects for select to authenticated
      using (bucket_id = 'fb-files' and public.fb_file_path_ok(name, false));
  end if;
end $$;

-- ===== 4. Статус и версия основного обращения — всем присоединённым (текст ответа — только автору основного: в нём могут быть данные его фирмы);
--         «Нужны уточнения» присоединённым показывается как «В работе»; время изменения — для счётчика у автора =====
create or replace function private.fb_changed()
 returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if (new.status is distinct from old.status and new.status <> 'new') or new.answer is distinct from old.answer or new.done_ver is distinct from old.done_ver then
    new.changed_at := now();
  end if;
  if new.status in ('done', 'rejected', 'withdrawn') and old.status not in ('done', 'rejected', 'withdrawn') then new.closed_at := now();
  elsif new.status not in ('done', 'rejected', 'withdrawn') then new.closed_at := null; end if;
  new.updated_at := now();
  return new;
end $function$;
revoke all on function private.fb_changed() from public, anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_trigger where tgrelid = 'public.feedback'::regclass and tgname = 'feedback_changed') then
    create trigger feedback_changed before update of status, answer, done_ver on public.feedback
      for each row execute function private.fb_changed();
  end if;
end $$;

create or replace function private.fb_to_children()
 returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if new.parent_id is null and (new.status is distinct from old.status or new.done_ver is distinct from old.done_ver) then
    update public.feedback set status = case when new.status = 'need_info' then 'in_work' else new.status end, done_ver = new.done_ver
     where parent_id = new.id and status <> 'withdrawn' and (status, coalesce(done_ver, '')) is distinct from (case when new.status = 'need_info' then 'in_work' else new.status end, coalesce(new.done_ver, ''));
  end if;
  return null;
end $function$;
revoke all on function private.fb_to_children() from public, anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_trigger where tgrelid = 'public.feedback'::regclass and tgname = 'feedback_to_children') then
    create trigger feedback_to_children after update of status, answer, done_ver on public.feedback
      for each row execute function private.fb_to_children();
  end if;
end $$;

-- ===== 5. Отправить обращение =====
-- p_answers: [{k, l, v}]; p_sig — подпись для дублей (только file:… и err:…); p_file_sha — sha256 всего файла (тот же файл от того же человека второй раз не принимается);
-- p_auto — запись ставит сам кабинет (файл не прочитан): повтор того же файла новой записи не создаёт.
-- Ответ: {id, no, joined_no?: номер основного, если присоединено; own?: true — дописано в своё открытое обращение; same_file?: true; again?: true}
create or replace function public.fb_submit(p_kind text, p_answers jsonb, p_page text default null, p_company uuid default null, p_meta jsonb default null,
  p_urgency text default null, p_sig text default null, p_file_sha text default null, p_auto boolean default false, p_app_ver text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := (select auth.uid()); a jsonb; v_body text := ''; v_total integer := 0; v_id uuid; v_no bigint; m record; mine record; v_sig text := nullif(btrim(p_sig), '');
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  if p_kind not in ('idea', 'complaint', 'file', 'question', 'request') then raise exception 'Вид обращения'; end if;
  if jsonb_typeof(p_answers) <> 'array' or jsonb_array_length(p_answers) = 0 or jsonb_array_length(p_answers) > 12 then raise exception 'Заполните анкету'; end if;
  if length(p_answers::text) > 20000 then raise exception 'Слишком длинное обращение'; end if;
  for a in select * from jsonb_array_elements(p_answers) loop
    if length(coalesce(a ->> 'l', '')) > 200 or length(coalesce(a ->> 'k', '')) > 40 then raise exception 'Анкета'; end if;
    if length(coalesce(a ->> 'v', '')) > 2000 then raise exception 'Слишком длинный ответ: «%» — не больше 2000 знаков', left(a ->> 'l', 60); end if;
    v_total := v_total + length(coalesce(a ->> 'v', ''));
    if btrim(coalesce(a ->> 'v', '')) <> '' then v_body := v_body || case when v_body = '' then '' else E'\n' end || coalesce(nullif(a ->> 'l', '') || ': ', '') || btrim(a ->> 'v'); end if;
  end loop;
  if v_total > 6000 then raise exception 'Слишком длинное обращение — не больше 6000 знаков'; end if;
  if length(v_body) < 3 then raise exception 'Заполните анкету'; end if;
  if p_urgency is not null and p_urgency not in ('low', 'month', 'blocks', 'cant') then raise exception 'Срочность'; end if;
  if v_sig is not null and (p_kind not in ('file', 'complaint') or length(v_sig) > 400) then v_sig := null; end if;
  if p_meta is not null and length(p_meta::text) > 8000 then p_meta := jsonb_build_object('cut', true); end if;
  if p_company is not null and not private.is_member(p_company) then p_company := null; end if;

  -- тот же файл от того же человека — уже отправлен
  if p_file_sha is not null then
    select f.no into v_no from public.feedback_files ff join public.feedback f on f.id = ff.feedback_id
     where ff.user_id = me and ff.sha256 = p_file_sha and f.status <> 'withdrawn' order by f.created_at desc limit 1;   -- отозванное не мешает отправить файл снова
    if v_no is not null then return jsonb_build_object('same_file', true, 'no', v_no); end if;
  end if;

  -- та же подпись у своего открытого обращения: автозапись не повторяется; анкета дописывается в своё обращение (автозапись становится обращением с анкетой)
  if v_sig is not null then
    select id, no, auto, answers into mine from public.feedback
     where user_id = me and sig = v_sig and status not in ('done', 'rejected', 'withdrawn') order by created_at desc limit 1;
    if mine.id is not null then
      if p_auto then return jsonb_build_object('id', mine.id, 'no', mine.no, 'again', true); end if;
      if mine.auto then
        update public.feedback set auto = false, answers = p_answers, body = left(v_body, 4000), meta = coalesce(p_meta, meta), urgency = p_urgency,
               page = coalesce(left(p_page, 200), page), app_ver = coalesce(left(p_app_ver, 40), app_ver), company_id = coalesce(p_company, company_id)
         where id = mine.id;
      else
        if (select count(*) from jsonb_array_elements(coalesce(mine.answers, '[]'::jsonb)) x where x ->> 'k' = 'more') >= 20 then
          raise exception 'К обращению №% уже много дополнений — напишите новое обращение', mine.no; end if;
        update public.feedback set answers = coalesce(answers, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('k', 'more', 'l', 'Дополнение ' || to_char(now() at time zone 'Asia/Almaty', 'DD.MM HH24:MI'), 'v', left(v_body, 2000)))
         where id = mine.id;
      end if;
      return jsonb_build_object('id', mine.id, 'no', mine.no, 'own', not mine.auto);
    end if;
  end if;

  -- лимиты на человека (автозаписи тоже считаются)
  if (select count(*) from public.feedback where user_id = me and created_at > now() - interval '1 hour') >= 10
     or (select count(*) from public.feedback where user_id = me and created_at > now() - interval '1 day') >= 30 then
    raise exception 'Вы отправили много обращений подряд, попробуйте через час' using errcode = 'P0001';
  end if;

  -- такое же открытое обращение другого человека — присоединяем к нему
  select id, no into m from public.feedback where v_sig is not null and sig = v_sig and parent_id is null and user_id <> me and status not in ('done', 'rejected', 'withdrawn') order by created_at limit 1;
  -- присоединённому — только статус и версия основного, не текст ответа
  insert into public.feedback (kind, body, company_id, user_id, answers, page, app_ver, meta, urgency, sig, parent_id, auto, status, done_ver)
  select p_kind, left(v_body, 4000), p_company, me, p_answers, left(p_page, 200), left(p_app_ver, 40), p_meta, p_urgency, v_sig, m.id, coalesce(p_auto, false),
         case when x.status = 'need_info' then 'in_work' else coalesce(x.status, 'new') end, x.done_ver
    from (select 1) one left join public.feedback x on x.id = m.id
  returning id, no into v_id, v_no;
  if m.id is not null then
    update public.feedback set votes = votes + 1 where id = m.id;
    return jsonb_build_object('id', v_id, 'no', v_no, 'joined_no', m.no);
  end if;
  return jsonb_build_object('id', v_id, 'no', v_no);
end $function$;
revoke all on function public.fb_submit(text, jsonb, text, uuid, jsonb, text, text, text, boolean, text) from public, anon;
grant execute on function public.fb_submit(text, jsonb, text, uuid, jsonb, text, text, text, boolean, text) to authenticated, service_role;

-- ===== 6. Вложение загружено — проверить объект и записать =====
create or replace function public.fb_attach(p_feedback uuid, p_path text, p_kind text, p_name text, p_sha text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := (select auth.uid()); f record; o record; v_size bigint; v_month bigint;
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  if p_kind not in ('shot', 'file') then raise exception 'Вид вложения'; end if;
  select id, user_id, status into f from public.feedback where id = p_feedback;
  if f.id is null or f.user_id <> me then raise exception 'Обращение не найдено' using errcode = '42501'; end if;
  if f.status in ('done', 'rejected', 'withdrawn') then raise exception 'Обращение закрыто — вложения не добавить'; end if;
  if split_part(p_path, '/', 1) <> me::text or split_part(p_path, '/', 2) <> p_feedback::text then raise exception 'Путь вложения'; end if;
  if exists (select 1 from public.feedback_files where path = p_path) then return jsonb_build_object('ok', true, 'again', true); end if;
  if (select count(*) from public.feedback_files where feedback_id = p_feedback) >= 8 then raise exception 'К обращению — не больше 8 вложений'; end if;
  select name, metadata into o from storage.objects where bucket_id = 'fb-files' and name = p_path;
  if o.name is null then raise exception 'Файл не загрузился — попробуйте ещё раз'; end if;
  v_size := coalesce((o.metadata ->> 'size')::bigint, 0);
  -- скриншот — только JPEG (его перерисовал кабинет); файл — не картинка
  if p_kind = 'shot' and coalesce(o.metadata ->> 'mimetype', '') <> 'image/jpeg' then raise exception 'Скриншот — только JPEG'; end if;
  if p_kind = 'file' and coalesce(o.metadata ->> 'mimetype', '') like 'image/%' then raise exception 'Картинку прикладывайте как скриншот'; end if;
  select coalesce(sum(size), 0) into v_month from public.feedback_files where user_id = me and created_at > date_trunc('month', now());
  if v_month + v_size > 200 * 1024 * 1024 then raise exception 'Вложений за месяц больше 200 МБ — напишите обращение без файла или подождите до следующего месяца'; end if;
  insert into public.feedback_files (feedback_id, user_id, path, kind, name, size, mime, sha256)
  values (p_feedback, me, p_path, p_kind, left(coalesce(nullif(btrim(p_name), ''), 'файл'), 200), v_size, coalesce(o.metadata ->> 'mimetype', ''), nullif(left(p_sha, 64), ''));
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.fb_attach(uuid, text, text, text, text) from public, anon;
grant execute on function public.fb_attach(uuid, text, text, text, text) to authenticated, service_role;

-- ===== 7. Автор: ответить на «Нужны уточнения»; отметить, что видел =====
create or replace function public.fb_reply(p_id uuid, p_text text)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := (select auth.uid()); f record; t text := btrim(coalesce(p_text, ''));
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  if length(t) < 2 then raise exception 'Напишите ответ'; end if;
  if length(t) > 2000 then raise exception 'Ответ — не больше 2000 знаков'; end if;
  select id, user_id, status, parent_id into f from public.feedback where id = p_id;
  if f.id is null or f.user_id <> me then raise exception 'Обращение не найдено' using errcode = '42501'; end if;
  if f.status in ('done', 'rejected', 'withdrawn') then raise exception 'Обращение закрыто'; end if;
  if (select count(*) from jsonb_array_elements(coalesce((select answers from public.feedback where id = p_id), '[]'::jsonb)) x where x ->> 'k' = 'more') >= 20 then
    raise exception 'К этому обращению уже много уточнений — напишите новое обращение'; end if;
  update public.feedback set answers = coalesce(answers, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('k', 'more', 'l', 'Уточнение ' || to_char(now() at time zone 'Asia/Almaty', 'DD.MM HH24:MI'), 'v', t)),
         updated_at = now() where id = p_id;
  -- ответ на «Нужны уточнения» возвращает основное обращение в «Принято»
  update public.feedback set status = 'new' where id = coalesce(f.parent_id, f.id) and status = 'need_info';
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.fb_reply(uuid, text) from public, anon;
grant execute on function public.fb_reply(uuid, text) to authenticated, service_role;

-- отметить увиденными только показанные автору обращения
create or replace function public.fb_seen(p_ids uuid[])
 returns void language sql security definer set search_path = '' as $function$
  update public.feedback set user_seen_at = now() where user_id = (select auth.uid()) and id = any(coalesce(p_ids, '{}')) and changed_at is not null and (user_seen_at is null or user_seen_at < changed_at);
$function$;
revoke all on function public.fb_seen(uuid[]) from public, anon;
grant execute on function public.fb_seen(uuid[]) to authenticated, service_role;

-- автор отзывает своё обращение — пока оно не «Сделано» и не «Не будем делать» (решение Жанны 09.12.2026); причину кабинет не спрашивает (10.12.2026),
-- p_reason/p_text необязательны и оставлены для совместимости.
-- Основное с присоединёнными: основным становится следующее по времени присоединённое (ответ ESEP не переносится — он был только автору);
-- присоединённое: отсоединяется, у основного «+N» меньше. Своё действие счётчик «Мои обращения» не зажигает.
create or replace function public.fb_withdraw(p_id uuid, p_reason text default null, p_text text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := (select auth.uid()); f record; v_new uuid; v_r text := nullif(btrim(coalesce(p_reason, '')), ''); v_t text := nullif(btrim(coalesce(p_text, '')), '');
begin
  if me is null then raise exception 'Войдите в кабинет' using errcode = '42501'; end if;
  select id, user_id, status, parent_id into f from public.feedback where id = p_id for update;
  if f.id is null or f.user_id <> me then raise exception 'Обращение не найдено' using errcode = '42501'; end if;
  if f.status in ('done', 'rejected', 'withdrawn') then raise exception 'Обращение уже закрыто'; end if;
  -- основное и его присоединённые — под блокировкой, чтобы одновременный отзыв не сбил «+N»
  perform 1 from public.feedback where id = coalesce(f.parent_id, f.id) or parent_id = coalesce(f.parent_id, f.id) for update;
  if v_r is not null and v_r not in ('self', 'mistake', 'other') then raise exception 'Причина'; end if;
  if length(coalesce(v_t, '')) > 500 then raise exception 'Причина — не больше 500 знаков'; end if;
  if f.parent_id is null then
    select id into v_new from public.feedback where parent_id = f.id and status <> 'withdrawn' order by created_at limit 1;
    if v_new is not null then
      update public.feedback set parent_id = null where id = v_new;
      update public.feedback set parent_id = v_new where parent_id = f.id;
      update public.feedback set votes = 1 + (select count(*) from public.feedback where parent_id = v_new and status <> 'withdrawn') where id = v_new;
    end if;
  else
    update public.feedback set votes = greatest(1, votes - 1) where id = f.parent_id;
  end if;
  update public.feedback set status = 'withdrawn', parent_id = null, votes = 1, withdrawn_at = now(),
         withdraw_reason = case when v_r is null and v_t is null then null else left(coalesce(v_r, 'other') || case when v_t is not null then ': ' || v_t else '' end, 520) end
   where id = f.id;
  update public.feedback set user_seen_at = now() where id = f.id;
  return jsonb_build_object('ok', true, 'new_main', v_new);
end $function$;
revoke all on function public.fb_withdraw(uuid, text, text) from public, anon;
grant execute on function public.fb_withdraw(uuid, text, text) to authenticated, service_role;

-- ===== 8. Администратор: статус и ответ, объединить, «Образец разобран» =====
create or replace function public.fb_admin_set(p_id uuid, p_status text, p_answer text default null, p_done_ver text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare f record; v_ans text := nullif(btrim(coalesce(p_answer, '')), '');
begin
  if not private.is_admin() then raise exception 'Нет доступа' using errcode = '42501'; end if;
  if p_status not in ('new', 'in_work', 'need_info', 'done', 'rejected') then raise exception 'Статус'; end if;
  select id, parent_id, answer, status, withdrawn_at, withdraw_reason into f from public.feedback where id = p_id for update;
  if f.id is null then raise exception 'Обращение не найдено'; end if;
  if f.parent_id is not null then raise exception 'Это обращение присоединено к другому — меняйте статус у основного'; end if;
  if p_status in ('need_info', 'rejected') and coalesce(v_ans, f.answer) is null then raise exception 'Напишите пользователю, что уточнить или почему не будем делать'; end if;
  if length(coalesce(v_ans, '')) > 2000 then raise exception 'Ответ — не больше 2000 знаков'; end if;
  update public.feedback set status = p_status,
         answer = coalesce(v_ans, answer), answered_at = case when v_ans is not null and v_ans is distinct from answer then now() else answered_at end,
         done_ver = case when p_status = 'done' then coalesce(nullif(btrim(coalesce(p_done_ver, '')), ''), done_ver) else done_ver end
   where id = p_id;
  -- администратор вернул отозванное: отметка отзыва снимается, в служебной заметке — запись, когда и какая была причина
  if f.status = 'withdrawn' then
    update public.feedback set withdrawn_at = null, withdraw_reason = null,
           admin_note = left(coalesce(admin_note || E'\n', '') || to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' — администратор вернул из «Отозвано» в «'
             || p_status || '»; отзыв был ' || coalesce(to_char(f.withdrawn_at at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI'), '—') || coalesce(', причина: ' || f.withdraw_reason, ''), 4000)
     where id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.fb_admin_set(uuid, text, text, text) from public, anon;
grant execute on function public.fb_admin_set(uuid, text, text, text) to authenticated, service_role;

-- присоединить обращение (и его присоединённые) к обращению №p_into
create or replace function public.fb_merge(p_id uuid, p_into bigint)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare f record; t record;
begin
  if not private.is_admin() then raise exception 'Нет доступа' using errcode = '42501'; end if;
  select id, no, parent_id, votes, status into f from public.feedback where id = p_id;
  if f.id is null then raise exception 'Обращение не найдено'; end if;
  select id, no, parent_id, status, answer, answered_at, done_ver into t from public.feedback where no = p_into;
  if t.id is null then raise exception 'Обращения №% нет', p_into; end if;
  if t.parent_id is not null then select id, no, parent_id, status, answer, answered_at, done_ver into t from public.feedback where id = t.parent_id; end if;
  if t.id = f.id then raise exception 'Нельзя объединить обращение с самим собой'; end if;
  if f.status = 'withdrawn' or t.status = 'withdrawn' then raise exception 'Отозванное обращение объединять нельзя'; end if;
  if f.parent_id is not null then update public.feedback set votes = greatest(1, votes - 1) where id = f.parent_id; end if;
  update public.feedback set parent_id = t.id, votes = 1 where parent_id = f.id or id = f.id;
  update public.feedback set status = case when t.status = 'need_info' then 'in_work' else t.status end, done_ver = t.done_ver where parent_id = t.id and status <> 'withdrawn';
  update public.feedback set votes = 1 + (select count(*) from public.feedback where parent_id = t.id and status <> 'withdrawn') where id = t.id;
  return jsonb_build_object('ok', true, 'into', t.no);
end $function$;
revoke all on function public.fb_merge(uuid, bigint) from public, anon;
grant execute on function public.fb_merge(uuid, bigint) to authenticated, service_role;

create or replace function public.fb_sample_done(p_id uuid, p_on boolean default true)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Нет доступа' using errcode = '42501'; end if;
  update public.feedback set sample_done_at = case when p_on then now() end where id = p_id and kind = 'file';
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.fb_sample_done(uuid, boolean) from public, anon;
grant execute on function public.fb_sample_done(uuid, boolean) to authenticated, service_role;

-- ===== 9. Счётчик «Управление»: присоединённые не считаются отдельно =====
-- Тело admin_badge есть только в базе (в бою может быть новее) — правка вставкой по опоре; итог проверяется после правки,
-- не получилось — след private.settings 'schema_warn:admin_badge_feedback' («Управление» → «Ошибки»), получилось — след снимается. Повторяемо.
do $$
declare d text; d2 text; err text;
  ok_new constant text := 'from public.feedback where status = ''new'' and parent_id is null';
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'admin_badge' limit 1;
  if d is null then err := 'функция admin_badge не найдена';
  elsif position(ok_new in d) = 0 then
    d2 := regexp_replace(d, 'from\s+public\.feedback\s+where\s+status\s*=\s*''new''\s*\)', ok_new || ')');
    if d2 = d then err := 'не найдена опора «from public.feedback where status = ''new'')» — присоединённые обращения считаются в счётчике';
    else begin execute d2; exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
    end if;
  end if;
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'admin_badge' limit 1;
  if d is null or position(ok_new in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:admin_badge_feedback',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261209_obrashcheniya.sql: ' || coalesce(err, 'правки нет в теле функции'))
    on conflict (k) do update set v = excluded.v;
    raise notice 'admin_badge: присоединённые обращения считаются отдельно — %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:admin_badge_feedback';
  end if;
end $$;
