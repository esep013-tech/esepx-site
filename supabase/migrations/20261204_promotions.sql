-- 04.12.2026 — Управление → «Акции»: запуск акции без правки кода (карточка docs/tasks/2026-12-04-akcii.md, этапы 1–3).
-- Решения Жанны 04.12.2026:
--   • скидка записывается фирме (promotion_grants) и показывается в кабинете; к деньгам не применяется, пока нет оплаты роботов в кабинете;
--     скидка — на первый оплаченный месяц после пробного; Kaspi («Продажи Kaspi Магазина в 1С») — без скидок;
--   • одновременно действует одна акция каждого вида (одна скидка, одно продление пробного);
--   • о скидке — плашка + сообщение в «Сообщения» фирмы (+ Telegram, если у человека включён получатель); видят владелец, главный бухгалтер, сопровождение;
--   • продление пробного — из активной акции (private.trial_promo_days), private.settings.trial_promo_* больше не читаются;
--   • подарок робота — не делаем.
-- Идемпотентно: можно применять повторно. Одинаково в esep-test и esep-cabinet (адреса проектов не нужны:
-- Telegram — через private.settings.functions_url и server_robot_key, как в 20261203_vat_threshold_on_oked.sql).
-- Дополняет 20261203_trial_stage1.sql и 20261203_trial_promo.sql (тела start_firm_trial, admin_trial_make_paid, trials_tick — из последних версий).

-- ===== 1. Таблицы =====
create table if not exists public.promotions (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  banner_text text not null default '' check (char_length(banner_text) <= 200),
  banner_btn text not null default '' check (char_length(banner_btn) <= 30),
  -- что даёт
  discount_pct integer check (discount_pct is null or discount_pct between 1 and 100),
  discount_on text not null default 'first_paid' check (discount_on in ('first_paid')),   -- первый оплаченный месяц после пробного
  robot_ids uuid[],                     -- на какие роботы скидка; null — все платные, кроме Kaspi
  trial_extra_days integer check (trial_extra_days is null or trial_extra_days between 1 and 60),
  -- кому скидка: after_trial — фирмам, у которых пробный закончился в срок акции; all — всем фирмам с подключёнными роботами; firms — выбранным
  audience text not null default 'after_trial' check (audience in ('after_trial', 'new_trial', 'all', 'firms')),
  company_ids uuid[] not null default '{}',
  starts_on date,
  ends_on date,
  use_until date,                       -- до какого числа можно воспользоваться скидкой; пусто — до конца акции
  show_site boolean not null default false,
  show_home boolean not null default true,
  show_trial boolean not null default true,
  status text not null default 'draft' check (status in ('draft', 'active', 'paused', 'stopped')),
  created_by uuid references auth.users(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  stopped_by uuid references auth.users(id) on delete set null,
  stopped_at timestamptz
);
create index if not exists promotions_status_idx on public.promotions(status);

create table if not exists public.promotion_log (
  id bigint generated always as identity primary key,
  promotion_id uuid not null references public.promotions(id) on delete cascade,
  at timestamptz not null default now(),
  by uuid references auth.users(id) on delete set null,
  action text not null,                 -- create, edit, start, pause, resume, stop, grant, cancel_grant
  company_id uuid references public.companies(id) on delete set null,
  before jsonb,
  after jsonb
);
create index if not exists promotion_log_promo_idx on public.promotion_log(promotion_id, at desc);

create table if not exists public.promotion_grants (
  id uuid primary key default gen_random_uuid(),
  promotion_id uuid not null references public.promotions(id) on delete cascade,
  company_id uuid not null references public.companies(id) on delete cascade,
  pct integer not null check (pct between 1 and 100),
  robot_ids uuid[],
  reason text not null default 'manual' check (reason in ('trial_ended', 'launch', 'manual')),
  use_until date,
  granted_at timestamptz not null default now(),
  event_id uuid,                        -- сообщение фирме о скидке (по нему Telegram шлёт только владельцу, главному бухгалтеру, сопровождению)
  cancelled_at timestamptz,
  cancelled_by uuid references auth.users(id) on delete set null,
  unique (promotion_id, company_id)
);
create index if not exists promotion_grants_company_idx on public.promotion_grants(company_id);
create index if not exists promotion_grants_event_idx on public.promotion_grants(event_id) where event_id is not null;

alter table public.promotions enable row level security;
alter table public.promotion_log enable row level security;
alter table public.promotion_grants enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'promotions' and policyname = 'promotions_admin_read') then
    create policy promotions_admin_read on public.promotions for select to authenticated using (private.is_admin());
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'promotion_log' and policyname = 'promotion_log_admin_read') then
    create policy promotion_log_admin_read on public.promotion_log for select to authenticated using (private.is_admin());
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'promotion_grants' and policyname = 'promotion_grants_read') then
    create policy promotion_grants_read on public.promotion_grants for select to authenticated
      using (private.is_admin() or exists (select 1 from public.memberships m where m.company_id = promotion_grants.company_id and m.user_id = auth.uid()
                                             and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)));
  end if;
end $$;
-- запись — только через функции ниже
revoke all on public.promotions, public.promotion_log, public.promotion_grants from anon, authenticated;
grant select on public.promotions, public.promotion_log, public.promotion_grants to authenticated;
grant all on public.promotions, public.promotion_log, public.promotion_grants to service_role;

-- Сообщение о скидке в «Сообщениях» фирмы видят только владелец, главный бухгалтер, сопровождение (и администратор ESEP).
-- Метка — events.promotion_id; дополнительная ОГРАНИЧИВАЮЩАЯ политика чтения: остальные события и прежние политики events не меняются
-- (restrictive складывается с ними через «и»), счётчики непрочитанных в кабинете читают events теми же правами — тоже не посчитают.
alter table public.events add column if not exists promotion_id uuid references public.promotions(id) on delete set null;
create index if not exists events_promotion_idx on public.events(promotion_id) where promotion_id is not null;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'events' and policyname = 'events_promo_roles') then
    create policy events_promo_roles on public.events as restrictive for select to authenticated
      using (promotion_id is null or private.is_admin()
             or exists (select 1 from public.memberships m where m.company_id = events.company_id and m.user_id = auth.uid()
                         and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)));
  end if;
end $$;

-- ===== 2. Служебное =====
create or replace function private.promo_today()
 returns date language sql stable set search_path = '' as $function$
  select (now() at time zone 'Asia/Almaty')::date;
$function$;
revoke all on function private.promo_today() from public, anon, authenticated;

-- акция действует в день d: запущена и d в сроке
create or replace function private.promo_live(p public.promotions, d date default null)
 returns boolean language sql stable set search_path = '' as $function$
  select p.status = 'active' and p.starts_on is not null and p.ends_on is not null
     and coalesce(d, private.promo_today()) between p.starts_on and p.ends_on;
$function$;
revoke all on function private.promo_live(public.promotions, date) from public, anon, authenticated;

create or replace function private.promo_log(p_promo uuid, p_action text, p_before jsonb default null, p_after jsonb default null, p_company uuid default null)
 returns void language sql security definer set search_path = '' as $function$
  insert into public.promotion_log(promotion_id, by, action, company_id, before, after) values (p_promo, auth.uid(), p_action, p_company, p_before, p_after);
$function$;
revoke all on function private.promo_log(uuid, text, jsonb, jsonb, uuid) from public, anon, authenticated;

-- что из акции пишется в журнал (без служебных отметок времени)
create or replace function private.promo_snap(p_promo uuid)
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select to_jsonb(p) - 'id' - 'created_by' - 'created_at' - 'updated_at' - 'stopped_by' - 'stopped_at' from public.promotions p where p.id = p_promo;
$function$;
revoke all on function private.promo_snap(uuid) from public, anon, authenticated;

-- названия роботов скидки — как в кабинете
create or replace function private.promo_robots_text(p_ids uuid[])
 returns text language sql stable security definer set search_path = '' as $function$
  select case when p_ids is null or cardinality(p_ids) = 0 then 'все роботы, кроме «Продажи Kaspi Магазина в 1С»'
              else (select string_agg('«' || r.name || '»', ', ' order by r.sort_order) from public.robots r where r.id = any(p_ids)) end;
$function$;
revoke all on function private.promo_robots_text(uuid[]) from public, anon, authenticated;

-- Telegram о скидке: только если у владельца, главного бухгалтера или сопровождения фирмы включён получатель «сразу».
-- tg-send берёт получателей из notify_event_targets (ниже — там же отсев по ролям для сообщений о скидке).
create or replace function private.promo_event_tg(p_event uuid, p_company uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_key text; v_url text;
begin
  if not exists (select 1 from public.memberships m join public.notify_targets t on t.owner_id = m.user_id
                  where m.company_id = p_company and t.enabled and t.mode = 'now'
                    and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)) then return; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return; end if;
  perform net.http_post(url := v_url || '/tg-send',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('event_id', p_event), timeout_milliseconds := 5000);
exception when others then
  return;   -- Telegram не должен мешать записи скидки
end $function$;
revoke all on function private.promo_event_tg(uuid, uuid) from public, anon, authenticated;

-- Записать скидку фирме по акции (один раз на акцию и фирму): запись + сообщение фирме + журнал. Возвращает id или null (уже была).
create or replace function private.promo_grant(p_promo uuid, p_company uuid, p_reason text)
 returns uuid language plpgsql security definer set search_path = '' as $function$
declare p public.promotions; gid uuid; eid uuid; uu date; firm text;
begin
  select * into p from public.promotions where id = p_promo;
  if p.id is null or coalesce(p.discount_pct, 0) <= 0 then return null; end if;
  select name into firm from public.companies where id = p_company and archived_at is null;
  if firm is null then return null; end if;
  uu := coalesce(p.use_until, p.ends_on);
  insert into public.promotion_grants(promotion_id, company_id, pct, robot_ids, reason, use_until)
  values (p.id, p_company, p.discount_pct, p.robot_ids, p_reason, uu)
  on conflict (promotion_id, company_id) do nothing returning id into gid;
  if gid is null then return null; end if;
  insert into public.events(company_id, promotion_id, title, body, severity, status)
  values (p_company, p.id, 'Скидка ' || p.discount_pct || '% на первый оплаченный месяц роботов',
          'По акции «' || p.title || '» фирме «' || firm || '» записана скидка ' || p.discount_pct || '% на первый оплаченный месяц роботов: '
            || private.promo_robots_text(p.robot_ids) || '.'
            || coalesce(' Воспользоваться — до ' || to_char(uu, 'DD.MM.YYYY') || ' включительно.', '')
            || ' Цены — вкладка «Роботы и отчёты» → «Посмотреть цены».', 'info', 'new')
  returning id into eid;
  update public.promotion_grants set event_id = eid where id = gid;
  perform private.promo_log(p.id, 'grant', null, jsonb_build_object('pct', p.discount_pct, 'reason', p_reason, 'use_until', uu), p_company);
  perform private.promo_event_tg(eid, p_company);
  return gid;
end $function$;
revoke all on function private.promo_grant(uuid, uuid, text) from public, anon, authenticated;

-- Пробный закончился (или стал платным): скидка по действующей акции «после пробного», если пробный закончился в срок акции
-- (p_ended — когда закончился пробный; по Казахстану). Возвращает строку для задачи администраторам.
drop function if exists private.promo_after_trial(uuid);
create or replace function private.promo_after_trial(p_company uuid, p_ended timestamptz default now())
 returns text language plpgsql security definer set search_path = '' as $function$
declare p public.promotions; gid uuid; txt text; d date := (coalesce(p_ended, now()) at time zone 'Asia/Almaty')::date;
begin
  for p in select * from public.promotions pr
            where pr.status = 'active' and coalesce(pr.discount_pct, 0) > 0 and pr.audience = 'after_trial' and private.promo_live(pr)
              and d between pr.starts_on and pr.ends_on
            order by pr.created_at loop
    gid := private.promo_grant(p.id, p_company, 'trial_ended');
    if gid is not null then
      txt := coalesce(txt || ' ', '') || 'По акции «' || p.title || '» фирме записана скидка ' || p.discount_pct || '% на первый оплаченный месяц роботов'
             || coalesce(' (воспользоваться до ' || to_char(coalesce(p.use_until, p.ends_on), 'DD.MM.YYYY') || ')', '') || '.';
    end if;
  end loop;
  return txt;
end $function$;
revoke all on function private.promo_after_trial(uuid, timestamptz) from public, anon, authenticated;

-- Скидка «всем фирмам с роботами» / «выбранным фирмам»: при запуске и раз в день, пока акция действует (фирмы, подключившие роботов позже, тоже получат)
create or replace function private.promo_grant_launch(p_promo uuid)
 returns integer language plpgsql security definer set search_path = '' as $function$
declare p public.promotions; c record; n int := 0;
begin
  select * into p from public.promotions where id = p_promo;
  if p.id is null or coalesce(p.discount_pct, 0) <= 0 or p.audience not in ('all', 'firms') or not private.promo_live(p) then return 0; end if;
  for c in select co.id from public.companies co
            where co.archived_at is null
              and ((p.audience = 'firms' and co.id = any(p.company_ids))
                or (p.audience = 'all' and exists (select 1 from public.company_robots cr where cr.company_id = co.id and cr.enabled and cr.status = 'active')))
              and not exists (select 1 from public.promotion_grants g where g.promotion_id = p.id and g.company_id = co.id) loop
    if private.promo_grant(p.id, c.id, 'launch') is not null then n := n + 1; end if;
  end loop;
  return n;
end $function$;
revoke all on function private.promo_grant_launch(uuid) from public, anon, authenticated;

create or replace function private.promo_tick()
 returns integer language plpgsql security definer set search_path = '' as $function$
declare r record; n int := 0;
begin
  for r in select id from public.promotions where status = 'active' and coalesce(discount_pct, 0) > 0 and audience in ('all', 'firms') loop
    n := n + private.promo_grant_launch(r.id);
  end loop;
  return n;
end $function$;
revoke all on function private.promo_tick() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from cron.job where jobname = 'promo-daily') then
    perform cron.schedule('promo-daily', '5 4 * * *', 'select private.promo_tick()');   -- 04:05 UTC = 09:05 Алматы, после trials-daily
  end if;
end $$;

-- Проверка перед запуском: понятные сообщения
create or replace function private.promo_check(p public.promotions)
 returns void language plpgsql stable set search_path = '' as $function$
begin
  if coalesce(p.discount_pct, 0) <= 0 and coalesce(p.trial_extra_days, 0) <= 0 then
    raise exception 'Укажите, что даёт акция: скидку или продление пробного периода';
  end if;
  if p.starts_on is null or p.ends_on is null then raise exception 'Укажите срок акции: с какого и по какое число'; end if;
  if p.ends_on < p.starts_on then raise exception 'Срок акции: дата «по» раньше даты «с»'; end if;
  if p.ends_on < private.promo_today() then raise exception 'Срок акции уже прошёл — поставьте дату «по» не раньше сегодняшней'; end if;
  if p.use_until is not null and p.use_until < p.starts_on then raise exception '«Воспользоваться до» — раньше начала акции'; end if;
  if (p.show_site or p.show_home or p.show_trial) and btrim(p.banner_text) = '' then
    raise exception 'Напишите текст плашки или снимите галочки «Где показывать»';
  end if;
  if coalesce(p.discount_pct, 0) > 0 and p.audience not in ('after_trial', 'all', 'firms') then raise exception 'Выберите, кому скидка'; end if;
  if coalesce(p.discount_pct, 0) > 0 and p.audience = 'firms' and cardinality(p.company_ids) = 0 then raise exception 'Выберите фирмы, которым скидка'; end if;
end $function$;
revoke all on function private.promo_check(public.promotions) from public, anon, authenticated;

-- ===== 3. Управление → «Акции» (только администратор ESEP) =====
create or replace function public.admin_promos()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare d date := private.promo_today();
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(to_jsonb(p) || jsonb_build_object(
      'live', private.promo_live(p, d),
      'robots_text', case when coalesce(p.discount_pct, 0) > 0 then private.promo_robots_text(p.robot_ids) end,
      'firms', (select coalesce(jsonb_agg(jsonb_build_object('id', co.id, 'name', co.name) order by co.name), '[]'::jsonb) from public.companies co where co.id = any(p.company_ids)),
      'grants', (select count(*) from public.promotion_grants g where g.promotion_id = p.id and g.cancelled_at is null),
      'author', (select full_name from public.profiles pf where pf.id = p.created_by))
      order by (p.status = 'stopped'), p.created_at desc)
    from public.promotions p), '[]'::jsonb);
end $function$;
revoke all on function public.admin_promos() from public, anon;
grant execute on function public.admin_promos() to authenticated, service_role;

-- Создать (p.id пусто) или изменить акцию. Остановленную не меняют — только «Копировать».
create or replace function public.admin_promo_save(p jsonb)
 returns uuid language plpgsql security definer set search_path = '' as $function$
declare v_id uuid := nullif(p->>'id', '')::uuid; old public.promotions; v public.promotions; ids uuid[]; firms uuid[]; b jsonb; a jsonb;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if v_id is not null then
    select * into old from public.promotions where id = v_id for update;
    if old.id is null then raise exception 'Акция не найдена'; end if;
    if old.status = 'stopped' then raise exception 'Акция остановлена — её нельзя изменить. Нажмите «Копировать», чтобы запустить такую же'; end if;
  end if;
  -- скидка — только на платных роботов (trial_ok: без подарочных контролёров порога); Kaspi без скидок
  ids := array(select x::uuid from jsonb_array_elements_text(coalesce(p->'robot_ids', '[]'::jsonb)) x);
  if cardinality(ids) > 0 then
    ids := array(select r.id from public.robots r where r.id = any(ids) and r.code <> 'kaspi_1c' and r.trial_ok);
    if cardinality(ids) = 0 then raise exception 'Kaspi и подарочные контролёры — без скидок: выберите других роботов или «Все роботы»'; end if;
  else ids := null; end if;
  firms := array(select co.id from public.companies co where co.id = any(array(select x::uuid from jsonb_array_elements_text(coalesce(p->'company_ids', '[]'::jsonb)) x)));
  v.title := btrim(coalesce(p->>'title', ''));
  if v.title = '' then raise exception 'Напишите название акции'; end if;
  v.banner_text := btrim(coalesce(p->>'banner_text', ''));
  v.banner_btn := btrim(coalesce(p->>'banner_btn', ''));
  v.discount_pct := nullif(nullif(p->>'discount_pct', ''), '0')::int;
  v.trial_extra_days := nullif(nullif(p->>'trial_extra_days', ''), '0')::int;
  v.audience := coalesce(nullif(p->>'audience', ''), case when v.discount_pct is null then 'new_trial' else 'after_trial' end);
  if v.discount_pct is null and v.audience <> 'new_trial' then v.audience := 'new_trial'; end if;
  v.robot_ids := case when v.discount_pct is not null then ids end;
  v.company_ids := case when v.audience = 'firms' then firms else '{}'::uuid[] end;
  v.starts_on := nullif(p->>'starts_on', '')::date;
  v.ends_on := nullif(p->>'ends_on', '')::date;
  v.use_until := case when v.discount_pct is not null then nullif(p->>'use_until', '')::date end;
  v.show_site := coalesce((p->>'show_site')::boolean, false);
  v.show_home := coalesce((p->>'show_home')::boolean, false);
  v.show_trial := coalesce((p->>'show_trial')::boolean, false);
  if v_id is null then
    insert into public.promotions(title, banner_text, banner_btn, discount_pct, robot_ids, trial_extra_days, audience, company_ids,
                                  starts_on, ends_on, use_until, show_site, show_home, show_trial, status, created_by)
    values (v.title, v.banner_text, v.banner_btn, v.discount_pct, v.robot_ids, v.trial_extra_days, v.audience, v.company_ids,
            v.starts_on, v.ends_on, v.use_until, v.show_site, v.show_home, v.show_trial, 'draft', auth.uid())
    returning id into v_id;
    perform private.promo_log(v_id, 'create', null, private.promo_snap(v_id));
    return v_id;
  end if;
  b := private.promo_snap(v_id);
  update public.promotions set title = v.title, banner_text = v.banner_text, banner_btn = v.banner_btn, discount_pct = v.discount_pct,
         robot_ids = v.robot_ids, trial_extra_days = v.trial_extra_days, audience = v.audience, company_ids = v.company_ids,
         starts_on = v.starts_on, ends_on = v.ends_on, use_until = v.use_until, show_site = v.show_site, show_home = v.show_home,
         show_trial = v.show_trial, updated_at = now()
   where id = v_id returning * into v;
  -- запущенную акцию проверяем так же, как при запуске; конфликт видов — тоже
  if v.status in ('active', 'paused') then
    perform private.promo_check(v);
    if v.status = 'active' and exists (select 1 from public.promotions o where o.id <> v.id and o.status = 'active'
              and daterange(o.starts_on, o.ends_on, '[]') && daterange(v.starts_on, v.ends_on, '[]')
              and ((coalesce(o.discount_pct, 0) > 0 and coalesce(v.discount_pct, 0) > 0) or (coalesce(o.trial_extra_days, 0) > 0 and coalesce(v.trial_extra_days, 0) > 0))) then
      raise exception 'В эти даты уже действует акция того же вида — сначала остановите её или поставьте на паузу';
    end if;
  end if;
  a := private.promo_snap(v_id);
  if a is distinct from b then
    perform private.promo_log(v_id, 'edit',
      (select coalesce(jsonb_object_agg(k, b->k), '{}'::jsonb) from jsonb_object_keys(a) k where a->k is distinct from b->k),
      (select coalesce(jsonb_object_agg(k, a->k), '{}'::jsonb) from jsonb_object_keys(a) k where a->k is distinct from b->k));
  end if;
  if v.status = 'active' then perform private.promo_grant_launch(v.id); end if;
  return v_id;
end $function$;
revoke all on function public.admin_promo_save(jsonb) from public, anon;
grant execute on function public.admin_promo_save(jsonb) to authenticated, service_role;

-- Запустить / пауза / продолжить / остановить.
-- Если в те же даты уже действует акция того же вида — возвращает {conflict:[{id,title}]}; с p_stop_other = true останавливает её и запускает эту.
create or replace function public.admin_promo_status(p_id uuid, p_status text, p_stop_other boolean default false)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v public.promotions; o record; conf jsonb; act text; n int := 0;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_status not in ('active', 'paused', 'stopped') then raise exception 'Неизвестное действие'; end if;
  perform pg_advisory_xact_lock(hashtext('promotions:status'));
  select * into v from public.promotions where id = p_id for update;
  if v.id is null then raise exception 'Акция не найдена'; end if;
  if v.status = 'stopped' then raise exception 'Акция остановлена — нажмите «Копировать», чтобы запустить такую же'; end if;
  if v.status = p_status then return jsonb_build_object('ok', true); end if;
  if p_status = 'paused' and v.status <> 'active' then raise exception 'На паузу ставят только запущенную акцию'; end if;
  if p_status = 'active' then
    perform private.promo_check(v);
    select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'title', x.title)), '[]'::jsonb) into conf
      from public.promotions x
     where x.id <> v.id and x.status = 'active'
       and daterange(x.starts_on, x.ends_on, '[]') && daterange(v.starts_on, v.ends_on, '[]')
       and ((coalesce(x.discount_pct, 0) > 0 and coalesce(v.discount_pct, 0) > 0) or (coalesce(x.trial_extra_days, 0) > 0 and coalesce(v.trial_extra_days, 0) > 0));
    if jsonb_array_length(conf) > 0 then
      if not p_stop_other then return jsonb_build_object('ok', false, 'conflict', conf); end if;
      for o in select (e->>'id')::uuid as id from jsonb_array_elements(conf) e loop
        update public.promotions set status = 'stopped', stopped_at = now(), stopped_by = auth.uid(), updated_at = now() where id = o.id;
        perform private.promo_log(o.id, 'stop', null, jsonb_build_object('reason', 'запущена акция «' || v.title || '»'));
      end loop;
    end if;
  end if;
  act := case when p_status = 'stopped' then 'stop' when p_status = 'paused' then 'pause' when v.status = 'paused' then 'resume' else 'start' end;
  update public.promotions set status = p_status, updated_at = now(),
         stopped_at = case when p_status = 'stopped' then now() end, stopped_by = case when p_status = 'stopped' then auth.uid() end
   where id = v.id;
  perform private.promo_log(v.id, act, jsonb_build_object('status', v.status), jsonb_build_object('status', p_status));
  if p_status = 'active' then n := private.promo_grant_launch(v.id); end if;
  return jsonb_build_object('ok', true, 'granted', n);
end $function$;
revoke all on function public.admin_promo_status(uuid, text, boolean) from public, anon;
grant execute on function public.admin_promo_status(uuid, text, boolean) to authenticated, service_role;

create or replace function public.admin_promo_log(p_id uuid)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'action', l.action, 'who', pf.full_name, 'firm', co.name, 'before', l.before, 'after', l.after) order by l.at desc, l.id desc)
    from public.promotion_log l
    left join public.profiles pf on pf.id = l.by
    left join public.companies co on co.id = l.company_id
   where l.promotion_id = p_id), '[]'::jsonb);
end $function$;
revoke all on function public.admin_promo_log(uuid) from public, anon;
grant execute on function public.admin_promo_log(uuid) to authenticated, service_role;

create or replace function public.admin_promo_grants(p_id uuid)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'company_id', g.company_id, 'firm', co.name, 'pct', g.pct, 'reason', g.reason,
      'use_until', g.use_until, 'granted_at', g.granted_at, 'cancelled_at', g.cancelled_at) order by g.granted_at desc)
    from public.promotion_grants g left join public.companies co on co.id = g.company_id
   where g.promotion_id = p_id), '[]'::jsonb);
end $function$;
revoke all on function public.admin_promo_grants(uuid) from public, anon;
grant execute on function public.admin_promo_grants(uuid) to authenticated, service_role;

create or replace function public.admin_grant_cancel(p_grant uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_promo uuid; v_company uuid;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  update public.promotion_grants set cancelled_at = now(), cancelled_by = auth.uid()
   where id = p_grant and cancelled_at is null returning promotion_id, company_id into v_promo, v_company;
  if v_promo is null then raise exception 'Скидка не найдена или уже отменена'; end if;
  perform private.promo_log(v_promo, 'cancel_grant', null, null, v_company);
end $function$;
revoke all on function public.admin_grant_cancel(uuid) from public, anon;
grant execute on function public.admin_grant_cancel(uuid) to authenticated, service_role;

-- ===== 4. Плашки для сайта и кабинета =====
-- Сайт без входа: только текст, кнопка, даты и сколько дней пробного сейчас. Никаких фирм, скидок по фирмам, авторов.
create or replace function public.promo_banner()
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select jsonb_build_object(
    'trial_days', private.trial_days(),
    'items', coalesce((select jsonb_agg(jsonb_build_object('text', p.banner_text, 'btn', p.banner_btn, 'starts_on', p.starts_on, 'ends_on', p.ends_on) order by p.updated_at desc)
                         from public.promotions p
                        where private.promo_live(p) and p.show_site and p.audience <> 'firms' and btrim(p.banner_text) <> ''), '[]'::jsonb));
$function$;
revoke all on function public.promo_banner() from public;
grant execute on function public.promo_banner() to anon, authenticated, service_role;

-- Кабинет: действующие акции для «Главной» и окна пробного + скидки фирм пользователя (владелец, главный бухгалтер, сопровождение)
create or replace function public.promo_active()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare me uuid := auth.uid(); d date := private.promo_today();
begin
  if me is null then raise exception 'Нужно войти в кабинет'; end if;
  return jsonb_build_object(
    'promos', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'text', p.banner_text, 'btn', p.banner_btn, 'ends_on', p.ends_on,
                          'pct', p.discount_pct, 'trial_days', p.trial_extra_days, 'audience', p.audience, 'show_home', p.show_home, 'show_trial', p.show_trial,
                          'use_until', coalesce(p.use_until, p.ends_on)) order by p.updated_at desc)
                 from public.promotions p
                where private.promo_live(p, d) and (p.show_home or p.show_trial) and p.audience <> 'firms' and btrim(p.banner_text) <> ''), '[]'::jsonb),
    'grants', coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'company_id', g.company_id, 'firm', co.name, 'pct', g.pct, 'use_until', g.use_until,
                          'title', p.title, 'robots', private.promo_robots_text(g.robot_ids)) order by g.granted_at desc)
                 from public.promotion_grants g
                 join public.promotions p on p.id = g.promotion_id
                 join public.companies co on co.id = g.company_id and co.archived_at is null
                where g.cancelled_at is null and (g.use_until is null or g.use_until >= d)
                  and exists (select 1 from public.memberships m where m.company_id = g.company_id and m.user_id = me
                               and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role))), '[]'::jsonb));
end $function$;
revoke all on function public.promo_active() from public, anon;
grant execute on function public.promo_active() to authenticated, service_role;

-- ===== 5. Пробный период — дни из акции =====
-- private.settings.trial_promo_until / trial_promo_days больше не читаются (ключи остаются, не используются).
create or replace function private.trial_promo_days(p_at timestamptz default now())
 returns integer language sql stable security definer set search_path = '' as $function$
  select coalesce(max(p.trial_extra_days), 0)::int from public.promotions p
   where coalesce(p.trial_extra_days, 0) > 0 and private.promo_live(p, (p_at at time zone 'Asia/Almaty')::date);
$function$;
revoke all on function private.trial_promo_days(timestamptz) from public, anon, authenticated;
grant execute on function private.trial_promo_days(timestamptz) to service_role;

-- последний день действующей акции с продлением пробного (null — акции нет)
create or replace function private.trial_promo_until(p_at timestamptz default now())
 returns date language sql stable security definer set search_path = '' as $function$
  select p.ends_on from public.promotions p
   where coalesce(p.trial_extra_days, 0) > 0 and private.promo_live(p, (p_at at time zone 'Asia/Almaty')::date)
   order by p.trial_extra_days desc, p.ends_on desc limit 1;
$function$;
revoke all on function private.trial_promo_until(timestamptz) from public, anon, authenticated;
grant execute on function private.trial_promo_until(timestamptz) to service_role;

-- для кабинета (прежние поля — для открытых старых вкладок) + текст и места показа акции с продлением пробного
create or replace function public.trial_offer()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare me uuid := auth.uid(); pd int := private.trial_promo_days(); v_text text; v_home boolean := false; v_trial boolean := false;
begin
  if me is null then raise exception 'Нужно войти в кабинет'; end if;
  if pd > 0 then
    select pr.banner_text, pr.show_home, pr.show_trial into v_text, v_home, v_trial from public.promotions pr
     where coalesce(pr.trial_extra_days, 0) > 0 and private.promo_live(pr) order by pr.trial_extra_days desc, pr.ends_on desc limit 1;
  end if;
  return jsonb_build_object(
    'base', 14,
    'days', 14 + pd,
    'promo_days', pd,
    'promo_until', case when pd > 0 then to_char(private.trial_promo_until(), 'YYYY-MM-DD') end,
    'promo_text', nullif(btrim(coalesce(v_text, '')), ''),
    'promo_home', coalesce(v_home, false),
    'promo_trial', coalesce(v_trial, false),
    'used', exists (select 1 from public.robot_trials where user_id = me));
end $function$;
revoke all on function public.trial_offer() from public, anon;
grant execute on function public.trial_offer() to authenticated, service_role;

-- Включить пробный — как в 20261203_trial_promo.sql; дата конца акции — из private.trial_promo_until()
create or replace function public.start_firm_trial(p_company uuid)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := auth.uid(); c record; t record; tid uuid; codes text[] := '{}'; r record; a record; kid uuid; nm text; nd int := private.trial_days();
begin
  if me is null then raise exception 'Нужно войти в кабинет'; end if;
  if not exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = me
                  and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)) then
    raise exception 'Пробный период могут включить владелец, главный бухгалтер или сопровождение фирмы';
  end if;
  select id, name, bin, archived_at, onec_url into c from public.companies where id = p_company;
  if c.id is null then raise exception 'Фирма не найдена'; end if;
  if c.archived_at is not null then raise exception 'Фирма в архиве — сначала верните её из архива'; end if;
  if coalesce(c.bin, '') !~ '^\d{12}$' then raise exception 'Укажите БИН фирмы (12 цифр) в «Настройках фирмы» — пробный период привязан к БИН'; end if;
  perform pg_advisory_xact_lock(hashtext('robot_trial:' || c.bin));
  perform pg_advisory_xact_lock(hashtext('robot_trial:' || me::text));
  select * into t from public.robot_trials where bin = c.bin;
  if t.id is not null then
    raise exception '%', 'Пробный период уже был у этой фирмы' || coalesce(' (до ' || to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY') || ')', '');
  end if;
  select * into t from public.robot_trials where user_id = me;
  if t.id is not null then
    select co.name into nm from public.companies co where co.id = t.company_id;
    raise exception '%', 'Ваш пробный период уже использован' || coalesce(' — у фирмы «' || nm || '»', '') || coalesce(' (до ' || to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY') || ')', '');
  end if;
  if exists (select 1 from public.company_robots cr where cr.company_id = p_company and cr.enabled and cr.status = 'active' and not cr.is_trial) then
    raise exception 'У фирмы уже работают подключённые роботы — пробный период для фирм без роботов';
  end if;
  insert into public.robot_trials(bin, company_id, user_id) values (c.bin, p_company, me) returning id into tid;
  for r in select id, code from public.robots where is_active and trial_ok order by sort_order loop
    -- уже настроенные (status = 'active', в том числе на паузе) не трогаем: иначе пробный включил бы платного робота без срока
    if exists (select 1 from public.company_robots cr where cr.company_id = p_company and cr.robot_id = r.id and cr.status = 'active') then continue; end if;
    update public.company_robots set enabled = true, status = 'setup', is_trial = true, trial_until = null, requested_by = me
     where company_id = p_company and robot_id = r.id;
    if not found then
      insert into public.company_robots(company_id, robot_id, enabled, status, is_trial, requested_by)
      values (p_company, r.id, true, 'setup', true, me);
    end if;
    codes := codes || r.code;
  end loop;
  -- задача администраторам ESEP: настроить роботов пробного периода
  for a in select user_id from public.platform_admins loop
    kid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
    values ('Пробный период: настроить роботов — ' || c.name,
            'Клиент включил пробный период (' || nd || ' дней) для фирмы «' || c.name || '», БИН ' || c.bin || '. Роботы ждут настройки: [«Управление»](#admin/tasks). '
              || 'Дни пробного начнутся с первого «Готов к работе»'
              || case when private.trial_promo_days() > 0 then ' (по акции — ' || nd || ' дней, если первый робот заработает до '
                        || to_char(private.trial_promo_until(), 'DD.MM.YYYY') || ' включительно)' else '' end || '.'
              || case when c.onec_url is null then ' Адрес облачной 1С у фирмы пока не указан.' else '' end,
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'trial:setup:' || tid || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); end if;
  end loop;
  return jsonb_build_object('trial_id', tid, 'codes', to_jsonb(codes), 'need_1c', c.onec_url is null, 'days', nd);
end $function$;
revoke all on function public.start_firm_trial(uuid) from public, anon;
grant execute on function public.start_firm_trial(uuid) to authenticated, service_role;

-- «Сделать платным» — как в trial_stage1 + скидка по действующей акции «после пробного»
create or replace function public.admin_trial_make_paid(p_company uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_ended timestamptz;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  -- когда закончился пробный (ещё идёт — сейчас): скидка «после пробного» — только если это в срок акции
  select min(coalesce(ended_at, now())) into v_ended from public.robot_trials where company_id = p_company and paid_at is null;
  update public.robot_trials set paid_at = now(), ended_at = coalesce(ended_at, now())
   where company_id = p_company and paid_at is null;
  if found then perform private.promo_after_trial(p_company, v_ended); end if;
  -- настроенные пробные роботы становятся платными и снова работают; ненастроенные остаются в «Ждут настройки»
  update public.company_robots set is_trial = false, trial_until = null,
         enabled = case when status = 'active' then true else enabled end
   where company_id = p_company and is_trial;
end $function$;
revoke all on function public.admin_trial_make_paid(uuid) from public, anon;
grant execute on function public.admin_trial_make_paid(uuid) to authenticated, service_role;

-- Ежедневная проверка — как в trial_stage1 + скидка по акции «после пробного» и строка о ней в задаче администраторам
create or replace function private.trials_tick()
 returns integer language plpgsql security definer set search_path = '' as $function$
declare t record; a record; kid uuid; n int := 0; d text; who text; promo text;
begin
  for t in select rt.*, co.name as firm from public.robot_trials rt join public.companies co on co.id = rt.company_id
            where rt.started_at is not null and rt.ended_at is null and rt.paid_at is null and rt.warned_at is null
              and rt.ends_at > now() and rt.ends_at <= now() + interval '3 days' loop
    d := to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY');
    insert into public.events(company_id, title, body, severity, status)
    values (t.company_id, 'Пробный период роботов закончится ' || d,
            'Пробный период роботов по фирме «' || t.firm || '» закончится ' || d || '. Чтобы роботы продолжили работу, подключите их: вкладка «Роботы и отчёты» → «Посмотреть цены».', 'warning', 'new');
    update public.robot_trials set warned_at = now() where id = t.id;
    n := n + 1;
  end loop;
  for t in select rt.*, co.name as firm from public.robot_trials rt left join public.companies co on co.id = rt.company_id
            where rt.started_at is not null and rt.ended_at is null and rt.paid_at is null and rt.ends_at <= now() loop
    d := to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY');
    update public.robot_trials set ended_at = now() where id = t.id;
    if t.company_id is null then continue; end if;
    -- пауза: настройки и отчёты сохраняются
    update public.company_robots set enabled = false where company_id = t.company_id and is_trial and enabled;
    insert into public.events(company_id, title, body, severity, status)
    values (t.company_id, 'Пробный период роботов закончился',
            'Пробный период по фирме «' || t.firm || '» закончился ' || d || '. Роботы на паузе, их отчёты сохранены в «Сообщениях». Чтобы роботы снова работали, подключите их: вкладка «Роботы и отчёты» → «Посмотреть цены».', 'warning', 'new');
    promo := private.promo_after_trial(t.company_id, now());
    select full_name into who from public.profiles where id = t.user_id;
    for a in select user_id from public.platform_admins loop
      kid := null;
      insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
      values ('Пробный закончился: ' || t.firm,
              'Пробный период роботов закончился ' || d || '. Фирма «' || t.firm || '», БИН ' || t.bin || coalesce(', клиент: ' || who, '') || '. Связаться с клиентом. Пробные — [«Управление»](#admin/tasks) → «Пробные».'
                || coalesce(' ' || promo || ' Акции — [«Акции»](#admin/promo).', ''),
              a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'trial:end:' || t.id || ':' || a.user_id)
      on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
      if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, t.company_id); end if;
    end loop;
    n := n + 1;
  end loop;
  return n;
end $function$;
revoke all on function private.trials_tick() from public, anon, authenticated;

-- ===== 6. Telegram: сообщение о скидке — только владельцу, главному бухгалтеру, сопровождению =====
-- Тело — из 20261119_notify_targets_and_digest.sql, добавлено одно условие (последняя строка where: событие с меткой акции — только этим ролям).
create or replace function public.notify_event_targets(p_event uuid) returns jsonb
language sql stable security definer set search_path to '' as $$
  select coalesce(jsonb_agg(distinct t.address), '[]'::jsonb)
  from public.events e
  join public.memberships m on m.company_id = e.company_id
  join public.notify_targets t on t.owner_id = m.user_id and t.enabled and t.channel = 'telegram'
    and (t.mode = 'now' or (t.mode = 'important' and e.severity::text = 'critical'))
  join public.profiles p on p.id = t.owner_id and p.blocked_at is null and p.archived_at is null
  where e.id = p_event
    and (m.role::text = 'owner' or m.robot_ids is null or e.robot_id is null or e.robot_id = any(m.robot_ids))
    and e.company_id = any(private.notify_target_firms(t))
    and (e.promotion_id is null or m.role::text in ('owner', 'chief_accountant', 'service'))
$$;
revoke all on function public.notify_event_targets(uuid) from public, anon, authenticated;
grant execute on function public.notify_event_targets(uuid) to service_role;

-- Метка акции у уже записанных сообщений о скидке (повторное применение ничего не меняет)
update public.events e set promotion_id = g.promotion_id
  from public.promotion_grants g where g.event_id = e.id and e.promotion_id is null;
