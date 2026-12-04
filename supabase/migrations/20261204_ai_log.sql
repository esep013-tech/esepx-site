-- Журнал ИИ: что и когда ушло в модель (карточка docs/tasks/2026-12-04-pomoshnik-bez-dannyh.md, П1).
-- Пишет только сервер (функции assistant и inv-1c через _shared/llm.ts, служебным ключом). Пользователям не виден.
-- Исходные значения масок в журнал не пишутся — только счётчики (masked) и метки → id (pseudo_map).
-- Срок хранения — 3 года (решение Жанны 04.12.2026): cron ai-log-clean раз в сутки.
-- Настройки (private.settings): ai_mask_sums — маскировать суммы в вопросах (по умолчанию 'true');
--   ai_inv_read — чтение нестандартных счетов поставщиков через ИИ (по умолчанию 'false', пока нет модели в РК).
-- Применять одинаково в esep-test и esep-cabinet. Идемпотентно.

create table if not exists public.ai_prompts (
  sha text primary key,
  text text not null,
  first_at timestamptz not null default now()
);

create table if not exists public.ai_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  user_id uuid,
  fn text not null,                 -- assistant | inv-1c
  provider text,                    -- openai | local | stub
  model text,
  host text,                        -- куда ушло (адрес сервера модели; для stub — 'stub')
  prompt_sha text references public.ai_prompts(sha),
  sent jsonb,                       -- ровно то, что ушло (после масок), без системного текста
  received text,                    -- ответ модели как есть
  calls jsonb,                      -- какие инструменты вызваны
  masked jsonb,                     -- сколько чего замаскировано (только счётчики)
  pseudo_map jsonb,                 -- метка → id фирмы/человека (не названия)
  blocked boolean not null default false,
  ok boolean not null default false,
  error text,
  ms int
);
create index if not exists ai_log_at_idx on public.ai_log (at desc);
create index if not exists ai_log_user_idx on public.ai_log (user_id, at desc);

alter table public.ai_prompts enable row level security;
alter table public.ai_log enable row level security;
revoke all on public.ai_prompts from anon, authenticated;
revoke all on public.ai_log from anon, authenticated;
-- политик нет: чтение — только admin_ai_log() (администратор ESEP), запись — служебным ключом

-- просмотр для «Управление → Журнал ИИ» (#admin/ai)
create or replace function public.admin_ai_log(p_from date default null, p_to date default null, p_user uuid default null)
 returns table (id bigint, at timestamptz, user_id uuid, who text, fn text, provider text, model text, host text,
                sent jsonb, received text, calls jsonb, masked jsonb, pseudo_map jsonb, blocked boolean, ok boolean, error text, ms int)
 language plpgsql stable security definer set search_path to '' as $$
begin
  if not coalesce((select public.am_i_admin()), false) then raise exception 'Только для администратора ESEP'; end if;
  return query
    select l.id, l.at, l.user_id, coalesce(nullif(p.full_name, ''), u.email::text, '—'), l.fn, l.provider, l.model, l.host,
           l.sent, l.received, l.calls, l.masked, l.pseudo_map, l.blocked, l.ok, l.error, l.ms
      from public.ai_log l
      left join public.profiles p on p.id = l.user_id
      left join auth.users u on u.id = l.user_id
     where (p_from is null or l.at >= (p_from::timestamp at time zone 'Asia/Qyzylorda'))
       and (p_to is null or l.at < ((p_to + 1)::timestamp at time zone 'Asia/Qyzylorda'))
       and (p_user is null or l.user_id = p_user)
     order by l.at desc
     limit 2000;
end $$;
revoke all on function public.admin_ai_log(date, date, uuid) from public, anon;
grant execute on function public.admin_ai_log(date, date, uuid) to authenticated;

-- настройки для серверных функций (только служебный ключ; список ключей закрыт)
create or replace function public.server_setting(p_k text)
 returns text language sql stable security definer set search_path to '' as $$
  select s.v from private.settings s
   where s.k = p_k and p_k in ('ai_mask_sums', 'ai_inv_read', 'tg_clients', 'tg_admin')
   limit 1
$$;
revoke all on function public.server_setting(text) from public, anon, authenticated;
grant execute on function public.server_setting(text) to service_role;

insert into private.settings (k, v) select 'ai_mask_sums', 'true' where not exists (select 1 from private.settings where k = 'ai_mask_sums');
insert into private.settings (k, v) select 'ai_inv_read', 'false' where not exists (select 1 from private.settings where k = 'ai_inv_read');

-- очистка: старше 3 лет
create or replace function private.ai_log_clean()
 returns int language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  delete from public.ai_log where at < now() - interval '3 years';
  get diagnostics n = row_count;
  delete from public.ai_prompts p where p.first_at < now() - interval '3 years'
     and not exists (select 1 from public.ai_log l where l.prompt_sha = p.sha);
  return n;
end $$;
revoke all on function private.ai_log_clean() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from cron.job where jobname = 'ai-log-clean') then
    perform cron.schedule('ai-log-clean', '15 21 * * *', 'select private.ai_log_clean()');   -- 21:15 UTC = 02:15 Алматы
  end if;
end $$;

-- проверка:
--   select relname, relrowsecurity from pg_class where relname in ('ai_log', 'ai_prompts');
--   select * from public.admin_ai_log(current_date - 1, current_date, null);   -- под администратором; под другим — ошибка
--   select jobname, schedule from cron.job where jobname = 'ai-log-clean';
