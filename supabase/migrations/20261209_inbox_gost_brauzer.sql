-- Ключ ЭЦП без проверки роботом UiPath (карточка docs/tasks/2026-12-09-gost-bez-uipath.md; решения Жанны 08.12.2026 22:54 и 22:57).
-- Браузер читает ключи НУЦ РК (RSA и ГОСТ) целиком: пароль, владелец, срок. Принимается только такой ключ — компьютер ESEP
-- (vault-inbox.ps1) кладёт его сразу в папку фирмы, как RSA; не прочитанный браузером ключ кабинет не отправляет.
-- Здесь — только доведение ключей, загруженных по прежней схеме (status 'check' или need_check): у кого браузер уже прочитал
-- сертификат (есть срок и ИИН/БИН владельца), компьютер ESEP переключит при следующем приёме (robot-api inbox_gost_list /
-- inbox_gost_done → gost_checked). Остальные — ручной путь администратора (README шаг 7, «Ключ проверен и переключён»).

-- ---------- компьютер ESEP (ключ почтового ящика): ключи прежней схемы, прочитанные браузером ----------
create or replace function public.inbox_gost_list()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', s.company_id, 'bin', c.bin, 'name', c.name, 'short_no', c.short_no,
      'file_name', s.file->>'name', 'mode', case when s.status = 'check' then 'pending' else 'active' end,
      'cert', jsonb_strip_nulls(jsonb_build_object('valid_from', s.file->>'valid_from', 'valid_to', s.file->>'valid_to',
        'owner_iin', s.file->>'owner_iin', 'owner_bin', s.file->>'owner_bin', 'owner_name', s.file->>'owner_name',
        'org', s.file->>'org', 'alg', s.file->>'alg'))) order by s.uploaded_at), '[]'::jsonb)
  from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
  where s.kind = 'ecp' and (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'))
    and coalesce(s.file->>'valid_to', '') ~ '^\d{4}-\d{2}-\d{2}$'
    and (coalesce(s.file->>'owner_iin', '') ~ '^\d{12}$' or coalesce(s.file->>'owner_bin', '') ~ '^\d{12}$');
$$;
revoke all on function public.inbox_gost_list() from public, anon, authenticated;
grant execute on function public.inbox_gost_list() to service_role;

-- ---------- раз в час: как было (7 дней — конверт не забран); ключ прежней схемы не проверен за 24 ч — задача администраторам ----------
create or replace function private.secret_inbox_tick()
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select id, company_id, kind from private.secret_inbox where status in ('wait','taken') and created_at < now() - interval '7 days' loop
    update private.secret_inbox set status = 'error', env = null, done_at = now(), error_code = 'expired_wait',
      error_text = 'компьютер ESEP не принял за 7 дней' where id = r.id;
    update public.firm_secrets set status = 'error', error_text = 'не принят за 7 дней — загрузите заново' where company_id = r.company_id and kind = r.kind;
    insert into public.secret_log(company_id, kind, action) values (r.company_id, r.kind, 'expired_wait');
  end loop;
  -- одна задача на фирму и загрузку (auto_key в ecp_gost_task), повторов нет
  for r in select s.company_id from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
           where s.kind = 'ecp' and (s.status = 'check' or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'))
             and coalesce(s.accepted_at, s.uploaded_at) < now() - interval '24 hours' loop
    perform private.ecp_gost_task(r.company_id, 'ключ загружен до 08.12.2026 22:57 и не переключён за 24 часа — проверить вручную');
  end loop;
end $$;
revoke all on function private.secret_inbox_tick() from public, anon, authenticated;
