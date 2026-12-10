-- Ночная копия хранилища Vaultwarden на компьютер ESEP (карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md, часть Б; ответы Жанны 10.12.2026).
-- Сервер db.esepx.kz (ops/kz/vault-backup.sh, cron 03:40) шифрует готовую ночную копию открытым ключом компьютера ESEP (ESEP-Backup-<kid>)
-- и кладёт в закрытый бакет esep-backup (держит 3 последних); компьютер ESEP (ops/esep-pc/vault-backup.ps1, 04:30) ключом вида 'backup'
-- получает ссылку на чтение последней копии (10 минут), расшифровывает, перешифровывает паролем копии и хранит 30 последних.
-- Здесь только служебные строки: имя файла, размер, sha256, kid, время, ошибка — без ключей и паролей.

-- ---------- бакет: закрытый, без политик для anon / authenticated (читает только service_role — robot-api выдаёт подписанную ссылку) ----------
insert into storage.buckets (id, name, public, file_size_limit)
values ('esep-backup', 'esep-backup', false, 1073741824)
on conflict (id) do update set public = false, file_size_limit = 1073741824;

-- ---------- журнал копий ----------
create table if not exists private.backup_log (
  id bigserial primary key,
  at timestamptz not null default now(),
  kind text not null check (kind in ('server','pc')),   -- server — сервер положил копию в бакет; pc — отчёт компьютера ESEP
  name text,                                            -- vault-ГГГГ-ММ-ДД.esepsrv
  size bigint,
  sha256 text,
  kid text,
  kept int,                                             -- pc: сколько копий хранит компьютер ESEP
  status text not null check (status in ('ok','error','skip')),
  error_text text,
  pruned_at timestamptz                                 -- server: файл удалён из бакета (там держим 3 последних)
);
create index if not exists backup_log_kind_at on private.backup_log(kind, at desc);
alter table private.backup_log enable row level security;
revoke all on private.backup_log from public, anon, authenticated;

-- ---------- ключ вида 'backup' (только backup_latest / backup_report) ----------
-- ограничение вида ключа пересоздаётся шире (данные не трогаются); уже разрешён 'backup' — ничего не делаем
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'robot_keys_scope_chk' and pg_get_constraintdef(oid) like '%backup%') then
    alter table public.robot_keys drop constraint if exists robot_keys_scope_chk;
    alter table public.robot_keys add constraint robot_keys_scope_chk check (scope in ('robot','inbox','backup'));
  end if;
end $$;

-- «Управление» → «Ключи для роботов» → «Ключ компьютера ESEP — копии хранилища» (показывается один раз)
create or replace function public.admin_new_backup_key(p_name text)
returns text language plpgsql security definer set search_path = '' as $function$
declare k text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  k := 'esep_' || encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.robot_keys(name, key_hash, key_hint, scope)
  values (coalesce(nullif(trim(p_name), ''), 'Компьютер ESEP — копии хранилища'), encode(extensions.digest(k, 'sha256'), 'hex'), right(k, 4), 'backup');
  return k;
end $function$;
revoke all on function public.admin_new_backup_key(text) from public, anon;
grant execute on function public.admin_new_backup_key(text) to authenticated;

-- ---------- сервер: строка о ночной копии (vault-backup.sh через psql под supabase_admin) ----------
create or replace function public.backup_server_put(p_name text, p_size bigint, p_sha256 text, p_kid text, p_status text, p_error text)
returns void language plpgsql security definer set search_path = '' as $function$
begin
  if p_status not in ('ok','error','skip') then raise exception 'status: ok | error | skip'; end if;
  if p_status = 'ok' and (p_name !~ '^vault-\d{4}-\d{2}-\d{2}\.esepsrv$' or p_sha256 !~ '^[0-9a-f]{64}$' or coalesce(p_size, 0) <= 0) then
    raise exception 'Копия: неверное имя, размер или sha256';
  end if;
  insert into private.backup_log(kind, name, size, sha256, kid, status, error_text)
  values ('server', nullif(left(p_name, 80), ''), p_size, nullif(lower(p_sha256), ''), nullif(left(p_kid, 40), ''), p_status, nullif(left(p_error, 500), ''));
end $function$;
revoke all on function public.backup_server_put(text, bigint, text, text, text, text) from public, anon, authenticated;
grant execute on function public.backup_server_put(text, bigint, text, text, text, text) to service_role;

-- сервер: какие копии убрать из бакета (держим p_keep последних удачных) и отметка «убрана»
create or replace function public.backup_server_prune(p_keep int default 3)
returns setof text language sql security definer set search_path = '' as $function$
  select name from private.backup_log where kind = 'server' and status = 'ok' and name is not null and pruned_at is null
  except
  select name from (select name, max(at) m from private.backup_log where kind = 'server' and status = 'ok' and name is not null
                     group by name order by m desc, max(id) desc limit greatest(p_keep, 1)) k
$function$;
revoke all on function public.backup_server_prune(int) from public, anon, authenticated;
grant execute on function public.backup_server_prune(int) to service_role;

create or replace function public.backup_server_pruned(p_name text)
returns void language sql security definer set search_path = '' as $function$
  update private.backup_log set pruned_at = now() where kind = 'server' and name = p_name and pruned_at is null
$function$;
revoke all on function public.backup_server_pruned(text) from public, anon, authenticated;
grant execute on function public.backup_server_pruned(text) to service_role;

-- ---------- robot-api, ключ 'backup' ----------
-- последняя удачная серверная копия, ещё лежащая в бакете → {name, size, sha256, kid, at} или null
create or replace function public.backup_latest()
returns jsonb language sql stable security definer set search_path = '' as $function$
  select jsonb_build_object('name', name, 'size', size, 'sha256', sha256, 'kid', kid, 'at', at)
    from private.backup_log where kind = 'server' and status = 'ok' and pruned_at is null
   order by at desc, id desc limit 1
$function$;
revoke all on function public.backup_latest() from public, anon, authenticated;
grant execute on function public.backup_latest() to service_role;

-- отчёт компьютера ESEP: забрал (ok) / уже есть (skip) / не смог (error)
create or replace function public.backup_pc_report(p_name text, p_sha256 text, p_size bigint, p_ok boolean, p_kept int, p_error text, p_skip boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $function$
begin
  insert into private.backup_log(kind, name, size, sha256, kept, status, error_text)
  values ('pc', nullif(left(p_name, 80), ''), p_size, nullif(lower(left(p_sha256, 64)), ''), p_kept,
          case when not p_ok then 'error' when p_skip then 'skip' else 'ok' end, nullif(left(p_error, 500), ''));
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.backup_pc_report(text, text, bigint, boolean, int, text, boolean) from public, anon, authenticated;
grant execute on function public.backup_pc_report(text, text, bigint, boolean, int, text, boolean) to service_role;

-- vault-sync.ps1: сколько действующих ключей ЭЦП не удалось сверить / положить вложением в запись фирмы (только число)
create or replace function public.vault_report_nocopy(p_n int)
returns void language plpgsql security definer set search_path = '' as $function$
begin
  if p_n is null or p_n < 0 or p_n > 100000 then return; end if;
  insert into private.settings(k, v) values ('vault_ecp_nocopy', p_n::text || '|' || to_char(now() at time zone 'Asia/Qyzylorda', 'YYYY-MM-DD"T"HH24:MI'))
  on conflict (k) do update set v = excluded.v;
end $function$;
revoke all on function public.vault_report_nocopy(int) from public, anon, authenticated;
grant execute on function public.vault_report_nocopy(int) to service_role;

-- ---------- «Управление» → «Ошибки»: строка «Копия хранилища» (только администратор, только чтение) ----------
-- предупреждения: серверной копии нет больше 26 ч / последняя серверная — ошибка / компьютер ESEP не забирал больше 26 ч /
-- последний отчёт компьютера — ошибка / новая копия меньше прошлой больше чем на 20 %
create or replace function public.admin_backup_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare s_ok private.backup_log; s_prev private.backup_log; s_last private.backup_log; p_ok private.backup_log; p_last private.backup_log; nc text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select * into s_ok from private.backup_log where kind = 'server' and status = 'ok' order by at desc, id desc limit 1;
  select * into s_prev from private.backup_log where kind = 'server' and status = 'ok' and id <> coalesce(s_ok.id, 0) order by at desc, id desc limit 1;
  select * into s_last from private.backup_log where kind = 'server' order by at desc, id desc limit 1;
  select * into p_ok from private.backup_log where kind = 'pc' and status in ('ok','skip') order by at desc, id desc limit 1;
  select * into p_last from private.backup_log where kind = 'pc' order by at desc, id desc limit 1;
  select v into nc from private.settings where k = 'vault_ecp_nocopy';
  return jsonb_build_object(
    'any', s_last.id is not null or p_last.id is not null,
    'server_at', s_ok.at, 'server_name', s_ok.name, 'server_size', s_ok.size, 'server_kid', s_ok.kid,
    'server_old', s_ok.id is null or s_ok.at < now() - interval '26 hours',
    'server_err', case when s_last.status = 'error' then coalesce(s_last.error_text, 'ошибка') end,
    'server_skip', case when s_last.status = 'skip' then coalesce(s_last.error_text, 'не отправлена') end,
    'shrink', s_ok.id is not null and s_prev.id is not null and s_prev.size > 0 and s_ok.size < s_prev.size * 0.8,
    'prev_size', s_prev.size,
    'pc_at', p_ok.at, 'pc_name', p_ok.name, 'pc_kept', p_ok.kept,
    'pc_old', p_ok.id is null or p_ok.at < now() - interval '26 hours',
    'pc_err', case when p_last.status = 'error' then coalesce(p_last.error_text, 'ошибка') end,
    'pc_err_at', case when p_last.status = 'error' then p_last.at end,
    'backup_keys', (select count(*) from public.robot_keys where scope = 'backup' and revoked_at is null),
    'ecp_nocopy', case when nc is not null then nullif(split_part(nc, '|', 1), '')::int end,
    'ecp_nocopy_at', case when nc is not null then nullif(split_part(nc, '|', 2), '') end);
end $function$;
revoke all on function public.admin_backup_status() from public, anon;
grant execute on function public.admin_backup_status() to authenticated;
