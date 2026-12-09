-- Срок ЭЦП фирмы — по ключу, загруженному в кабинет; робот его более ранней датой не перезаписывает
-- (карточка docs/tasks/2026-12-09-ecp-srok-robot.md; Жанна 09.12.2026 14:53: «ИП Билецкая — ключ принят, а фирма всё равно в «Требует решения»»).
--   • Причина: роботы UiPath пока входят по прежнему ключу (переход на кабинетный ключ отложен) и шлют robot-api action 'eds' со сроком
--     ключа, по которому вошли. robot-api писал его в companies.eds_valid_until — уже после того, как inbox_done / gost_checked записали
--     срок нового кабинетного ключа. Для принятого ключа (firm_secrets.ecp ok) private.ecp_eds_due брал eds_valid_until → снова
--     «действует до 17.12 — загрузите новый» на Главной, в сводке и в задаче «Продление ключей ЭЦП».
--   • Ключ ЭЦП у фирмы один (firm_secrets: company_id + kind), он главный: срок ЭЦП = срок принятого кабинетного ключа (RSA или ГОСТ).
--     Срок ключа, по которому вошёл робот, — для сведения в companies.eds_robot_until / eds_robot_at (пишет robot-api 'eds').
--   • Защита в базе (триггер companies_eds_cabinet_key): у фирмы с принятым кабинетным ключом и известным сроком eds_valid_until
--     всегда равен сроку ключа — кто бы ни писал (робот, старая версия robot-api, правка вручную); «проверено» при этом не сдвигается.
--   • private.ecp_eds_due: принятый ключ со сроком — его срок (не eds_valid_until).
--   • Исправление данных: у фирм с принятым кабинетным ключом eds_valid_until = срок ключа (у кого робот уже перезаписал).
-- Повторяемо: add column if not exists, create or replace, триггер — только если его ещё нет (без DROP).

alter table public.companies add column if not exists eds_robot_until date;
alter table public.companies add column if not exists eds_robot_at timestamptz;
comment on column public.companies.eds_robot_until is
  'Срок ключа ЭЦП, по которому робот вошёл на портал (robot-api eds) — для сведения. Срок ЭЦП фирмы — eds_valid_until (по кабинетному ключу, если он принят).';

-- срок принятого кабинетного ключа ЭЦП (firm_secrets.ecp ok, срок из файла); нет такого — null
create or replace function private.ecp_key_until(p_company uuid)
returns date language sql stable security definer set search_path = '' as $$
  select case when s.file->>'valid_to' ~ '^\d{4}-\d{2}-\d{2}$' then (s.file->>'valid_to')::date end
  from public.firm_secrets s where s.company_id = p_company and s.kind = 'ecp' and s.status = 'ok';
$$;
revoke all on function private.ecp_key_until(uuid) from public, anon, authenticated;

-- срок, по которому напоминать: новый ключ ждёт приёма / проверки — его срок (нет срока — не напоминать);
-- принятый ключ со сроком — его срок; иначе — eds_valid_until
create or replace function private.ecp_eds_due(p_company uuid, p_until date)
returns date language sql stable security definer set search_path = '' as $$
  select case when s.company_id is null then p_until
              when s.file->>'valid_to' ~ '^\d{4}-\d{2}-\d{2}$' then (s.file->>'valid_to')::date
              when s.status = 'ok' and coalesce(s.file->>'need_check', '') <> 'true' then p_until
              else null end
  from (select 1) one
  left join public.firm_secrets s on s.company_id = p_company and s.kind = 'ecp' and s.status in ('wait', 'check', 'ok');
$$;
revoke all on function private.ecp_eds_due(uuid, date) from public, anon, authenticated;

-- триггер: у фирмы с принятым кабинетным ключом срок ЭЦП — срок ключа; другая дата (робот, вручную) не записывается
create or replace function private.companies_eds_cabinet_key()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v date;
begin
  if new.eds_valid_until is not distinct from old.eds_valid_until then return new; end if;
  v := private.ecp_key_until(new.id);
  if v is not null and new.eds_valid_until is distinct from v then
    new.eds_valid_until := v;
    new.eds_checked_at := old.eds_checked_at;
  end if;
  return new;
end $$;
revoke all on function private.companies_eds_cabinet_key() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'companies_eds_cabinet_key' and tgrelid = 'public.companies'::regclass) then
    create trigger companies_eds_cabinet_key before update of eds_valid_until on public.companies
      for each row execute function private.companies_eds_cabinet_key();
  end if;
end $$;

-- исправление: робот уже перезаписал срок прежним ключом — вернуть срок принятого кабинетного ключа
update public.companies c set eds_valid_until = private.ecp_key_until(c.id)
 where private.ecp_key_until(c.id) is not null and c.eds_valid_until is distinct from private.ecp_key_until(c.id);
