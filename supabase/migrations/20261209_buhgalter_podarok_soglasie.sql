-- Подключение бухгалтера со своими клиентами (решения Жанны 09.12.2026, карточка 2026-12-09-podklyuchenie-buhgaltera.md)
-- Б3: «Оплачено до» всем фирмам пользователя одной кнопкой (только админ, журнал) + роботы, подключённые позже к его фирмам, получают ту же дату.
-- Б2: подтверждение «клиент согласен передать ESEP данные, ключ ЭЦП и доступ к 1С» — кто и когда, видно администратору.
-- Существующие функции не меняются: только новые таблицы, функции и триггер.

-- ---------- Б3: подарок пользователю ----------
create table if not exists public.user_gifts (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  paid_until date not null,
  note text,
  set_by uuid,
  set_at timestamptz not null default now()
);
alter table public.user_gifts enable row level security;
revoke all on public.user_gifts from anon, authenticated;

-- пользователи-владельцы фирм для отбора в «Управление → Оплаты → Подписки»: id, имя, почта, id его фирм, правило подарка
create or replace function public.admin_pay_users()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', p.id, 'name', p.full_name, 'email', p.email,
      'firms', (select jsonb_agg(c.id) from public.companies c where c.owner_id = p.id and c.archived_at is null),
      'gift', (select jsonb_build_object('paid_until', g.paid_until, 'note', g.note, 'set_at', g.set_at, 'set_by', sp.full_name)
                 from public.user_gifts g left join public.profiles sp on sp.id = g.set_by where g.user_id = p.id))
      order by coalesce(nullif(p.full_name, ''), p.email))
    from public.profiles p
   where exists (select 1 from public.companies c where c.owner_id = p.id and c.archived_at is null)
      or exists (select 1 from public.user_gifts g where g.user_id = p.id)), '[]'::jsonb);
end $$;

-- «Оплачено до» всем роботам всех фирм пользователя (он владелец) + правило для роботов, подключённых позже.
-- p_date = null — снять правило (даты у роботов остаются как есть).
create or replace function public.admin_user_gift_set(p_user uuid, p_date date, p_note text default 'подарок')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; g record; c record; n_f integer := 0; n_r integer := 0; k integer; v_who text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select coalesce(nullif(full_name, ''), email) into v_who from public.profiles where id = p_user;
  if v_who is null then raise exception 'Пользователь не найден'; end if;
  if p_date is not null and (p_date < v_today or p_date > v_today + 1100) then raise exception 'Проверьте дату «Оплачено до»: не раньше сегодня и не дальше трёх лет'; end if;
  select * into g from public.user_gifts where user_id = p_user;
  if p_date is null then
    delete from public.user_gifts where user_id = p_user;
    if g.user_id is not null then
      perform private.pay_log('user_gift', null, null, jsonb_build_object('paid_until', g.paid_until, 'note', g.note),
                              jsonb_build_object('user_id', p_user, 'user', v_who, 'paid_until', null));
    end if;
    return jsonb_build_object('firms', 0, 'robots', 0, 'removed', g.user_id is not null);
  end if;
  insert into public.user_gifts(user_id, paid_until, note, set_by, set_at)
  values (p_user, p_date, nullif(btrim(coalesce(p_note, '')), ''), auth.uid(), now())
  on conflict (user_id) do update set paid_until = excluded.paid_until, note = excluded.note, set_by = excluded.set_by, set_at = excluded.set_at;
  for c in select id from public.companies where owner_id = p_user and archived_at is null order by name loop
    n_f := n_f + 1;
    if exists (select 1 from public.company_robots where company_id = c.id and not gift) then
      k := public.admin_set_paid_until(c.id, null, p_date); n_r := n_r + coalesce(k, 0);
    end if;
  end loop;
  perform private.pay_log('user_gift', null, null,
                          case when g.user_id is not null then jsonb_build_object('paid_until', g.paid_until, 'note', g.note) end,
                          jsonb_build_object('user_id', p_user, 'user', v_who, 'paid_until', p_date, 'note', nullif(btrim(coalesce(p_note, '')), ''), 'firms', n_f, 'robots', n_r));
  return jsonb_build_object('firms', n_f, 'robots', n_r);
end $$;

-- робот, подключённый позже к фирме пользователя с подарком (или включённый снова), — та же дата «Оплачено до», а не бессрочно.
-- Пробный и подарочные контролёры не трогаем. Идёт после pay_guard (имя по алфавиту), поэтому сохранённая при отключении дата уже на месте.
create or replace function private.user_gift_fill()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_until date; v_today date := (now() at time zone 'Asia/Almaty')::date;
begin
  if coalesce(new.gift, false) or coalesce(new.is_trial, false) or not coalesce(new.enabled, false) then return new; end if;
  if tg_op = 'UPDATE' and old.enabled then return new; end if;
  select g.paid_until into v_until
    from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = new.company_id and g.paid_until >= v_today;
  if v_until is null or (new.paid_until is not null and new.paid_until >= v_until) then return new; end if;
  perform private.pay_log('paid_until_edit', new.company_id, new.robot_id, jsonb_build_object('paid_until', new.paid_until),
                          jsonb_build_object('paid_until', v_until, 'user_gift', true));
  new.paid_until := v_until; new.paid_off_at := null; new.paid_warned7_at := null; new.paid_warned1_at := null;
  return new;
end $$;
create or replace trigger zz_user_gift before insert or update of enabled on public.company_robots
  for each row execute function private.user_gift_fill();

-- ---------- Б2: подтверждение согласия клиента ----------
create table if not exists public.firm_data_consents (
  id bigint generated always as identity primary key,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  company_id uuid references public.companies(id) on delete set null,
  bin text,
  kind text not null check (kind in ('own', 'client')),
  source text not null check (source in ('bulk', 'ecp', 'secret')),
  version text not null default '2026-12-09',
  at timestamptz not null default now()
);
create index if not exists firm_data_consents_user_company on public.firm_data_consents(user_id, company_id);
alter table public.firm_data_consents enable row level security;
revoke all on public.firm_data_consents from anon, authenticated;
grant select on public.firm_data_consents to authenticated;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'firm_data_consents' and policyname = 'firm_data_consents_own') then
    create policy firm_data_consents_own on public.firm_data_consents for select to authenticated
      using (user_id = auth.uid() or private.is_admin());
  end if;
end $$;

-- записать подтверждение по фирмам, где пользователь состоит (повтор того же вида по той же фирме не пишется)
create or replace function public.firm_consent_give(p_companies uuid[], p_kind text, p_source text)
returns integer language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if auth.uid() is null then raise exception 'Войдите в кабинет'; end if;
  if p_kind not in ('own', 'client') or p_source not in ('bulk', 'ecp', 'secret') then raise exception 'Неверный вид подтверждения'; end if;
  insert into public.firm_data_consents(user_id, company_id, bin, kind, source)
  select auth.uid(), c.id, c.bin, p_kind, p_source
    from public.companies c
   where c.id = any(coalesce(p_companies, '{}'))
     and exists (select 1 from public.memberships m where m.company_id = c.id and m.user_id = auth.uid())
     and not exists (select 1 from public.firm_data_consents x where x.user_id = auth.uid() and x.company_id = c.id and x.kind = p_kind);
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.firm_consent_give(uuid[], text, text) from public, anon;
grant execute on function public.firm_consent_give(uuid[], text, text) to authenticated;

-- журнал подтверждений для администратора
create or replace function public.admin_firm_consents(p_limit integer default 500)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(x order by x.at desc) from (
      select f.at, f.kind, f.source, f.version, coalesce(co.bin, f.bin) as bin, co.name as firm, p.full_name as who, p.email
        from public.firm_data_consents f
        left join public.companies co on co.id = f.company_id
        left join public.profiles p on p.id = f.user_id
       order by f.at desc limit greatest(1, least(coalesce(p_limit, 500), 2000))) x), '[]'::jsonb);
end $$;

revoke all on function public.admin_pay_users() from public, anon;
revoke all on function public.admin_user_gift_set(uuid, date, text) from public, anon;
revoke all on function public.admin_firm_consents(integer) from public, anon;
grant execute on function public.admin_pay_users() to authenticated;
grant execute on function public.admin_user_gift_set(uuid, date, text) to authenticated;
grant execute on function public.admin_firm_consents(integer) to authenticated;
