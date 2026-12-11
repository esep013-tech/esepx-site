-- Сообщение «Роботы ESEP подключены к 1С» — только тем, кто может подключать 1С (решение Жанны 11.12.2026 14:32).
-- Видят: роли с правом «req_edit» (владелец, главный бухгалтер, сопровождение) и администратор ESEP.
-- Не видят: оператор 1С, руководитель и другие роли без права менять реквизиты.
--
-- Механизм общий: events.audience — имя права из role_rights() (null — все участники фирмы, как раньше).
-- Право проверяется по role_rights() — одно место; уже созданные сообщения не удаляются, а получают audience.
-- Идемпотентно: повторное применение ничего не ломает.

alter table public.events add column if not exists audience text;
comment on column public.events.audience is
  'Кому видно сообщение: null — всем участникам фирмы; иначе имя права из role_rights() (например req_edit) — только ролям с этим правом и администратору ESEP';

-- Ограничивающая политика чтения: остальные события и прежние политики events не меняются.
drop policy if exists events_audience on public.events;
create policy events_audience on public.events as restrictive for select to authenticated
  using (audience is null or private.is_admin() or public.firm_can(company_id, audience));

-- Telegram «сразу»: тот же фильтр по праву роли участника.
create or replace function public.notify_event_targets(p_event uuid)
 returns jsonb
 language sql
 stable security definer
 set search_path to ''
as $function$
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
    and (e.audience is null or public.role_can(m.role::text, e.audience))
$function$;

-- Подключение 1С завершено: сообщение фирмам базы — только с правом req_edit.
create or replace function public.onec_enroll_finish(p_hash text, p_ok boolean, p_error text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e private.onec_enroll; v_rep boolean;
begin
  select * into e from private.onec_enroll where code_hash = p_hash and step in ('claimed','error') and claimed_at > now() - interval '24 hours';
  if e.id is null then return jsonb_build_object('ok', false); end if;
  if not p_ok then
    update private.onec_enroll set step = 'error', error_text = left(p_error, 500) where id = e.id;
    return jsonb_build_object('ok', true);
  end if;
  select exists (select 1 from private.onec_cred where base = e.base and status = 'ok' and ct is not null) into v_rep;
  update private.onec_cred set login = coalesce(tmp_login, login), ct = tmp_ct, iv = tmp_iv, kid = tmp_kid, tmp_ct = null, tmp_iv = null, tmp_kid = null, tmp_at = null, tmp_login = null,
         status = 'ok', error_text = null, set_at = now(), set_by = e.created_by, checked_at = now()
   where base = e.base and tmp_ct is not null;
  if not found then return jsonb_build_object('ok', false); end if;
  update private.onec_enroll set step = 'ok', done_at = now(), error_text = null where id = e.id;
  insert into public.secret_log(company_id, kind, action, user_id, note)
  select co.id, 'onec', case when v_rep then 'replaced' else 'accepted' end, e.created_by, 'Пароль «Робота» 1С задан обработкой «Подключение ESEP»'
  from public.companies co where private.onec_base(co.onec_url) = e.base;
  insert into public.events (company_id, title, body, severity, status, audience)
  select co.id, 'Роботы ESEP подключены к 1С',
         'В 1С создан пользователь «Робот» с отдельным паролем. Пароль задаёт сервер ESEP, вам и сотрудникам не показывается; копия — в защищённом хранилище ESEP. Роботы ESEP работают с 1С этой фирмы.', 'info', 'new', 'req_edit'
  from public.companies co where private.onec_base(co.onec_url) = e.base and co.archived_at is null;
  return jsonb_build_object('ok', true, 'replaced', v_rep);
end $$;
revoke all on function public.onec_enroll_finish(text, boolean, text) from public, anon, authenticated;
grant execute on function public.onec_enroll_finish(text, boolean, text) to service_role;

-- Уже созданные такие сообщения — скрыть от ролей без права req_edit (данные не удаляются).
update public.events set audience = 'req_edit'
 where robot_id is null and audience is null and title = 'Роботы ESEP подключены к 1С';
