-- «⚙️ Техническая информация» из отчётов роботов (время цикла, число запросов) — видит только администратор ESEP (решение Жанны 05.12.2026).
-- Отдельная таблица: в events её читают участники фирмы, сюда — только private.is_admin(). Пишет robot-api (service role).
create table if not exists public.event_tech (
  event_id   uuid primary key references public.events(id) on delete cascade,
  company_id uuid references public.companies(id) on delete cascade,
  robot_id   uuid references public.robots(id) on delete set null,
  tech       text not null,
  created_at timestamptz not null default now()
);
alter table public.event_tech enable row level security;
revoke all on public.event_tech from anon, authenticated;
grant select on public.event_tech to authenticated;
drop policy if exists "event_tech: admin reads" on public.event_tech;
create policy "event_tech: admin reads" on public.event_tech for select to authenticated using (private.is_admin());
create index if not exists event_tech_created on public.event_tech (created_at desc);

-- перенос из events.details.tech (05.12.2026 туда успел записать robot-api и разовая чистка отчётов)
insert into public.event_tech (event_id, company_id, robot_id, tech, created_at)
  select id, company_id, robot_id, details->>'tech', created_at from public.events where details ? 'tech'
  on conflict (event_id) do nothing;
update public.events set details = nullif(details - 'tech', '{}'::jsonb) where details ? 'tech';
