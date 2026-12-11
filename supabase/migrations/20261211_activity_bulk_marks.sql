-- «История»: «Отметить все» — одна строка журнала на пачку, а не строка на каждый документ
-- (карточка docs/tasks/2026-12-11-originaly-istoriya-pachkoy.md; Жанна 11.12.2026: «в Истории каждая галочка отдельной строкой — ужас»).
--   Было: set_event_marks в цикле зовёт set_event_mark, каждая вставка/удаление в event_marks — триггер private.act_marks пишет строку
--   в activity_log (48 галочек = 48 строк). «Сделано» (my_done_stats) и вечерняя сводка (notify_digest_data) считали строки журнала.
--   Стало: activity_log.n (сколько документов в строке, null = 1) и activity_log.items (список для «Показать документы»:
--   [{"num","date","who"}] из events.details на сервере, не со слов кабинета; не нашли пункт — {"key": подпись пункта}).
--   set_event_marks: если реально меняется больше одного пункта — на время цикла флаг esep.bulk_mark (только эта транзакция),
--   триггер act_marks при флаге молчит, после цикла — одна строка «Отметил(а) отработанными: 48 документов — «<робот>», <блок>».
--   Один пункт — как раньше (строку пишет триггер). activity_list отдаёт n и items; my_done_stats и notify_digest_data
--   считают отметки суммой n (иначе «Сделано» и сводка упали бы с 48 до 1).
-- Тела act_marks, activity_list, my_done_stats, notify_digest_data есть только в базе — правки вставкой по опоре (как 20261209_svodka_srok_zadach.sql).
-- raise exception не ставим (sync.sh — одна транзакция на файл): итог проверяется после правки, не вышло — след
-- private.settings 'schema_warn:activity_bulk_marks' (admin_schema_warn → «Управление» → «Ошибки»). Повторяемо: исправленное не трогает.

alter table public.activity_log add column if not exists n int;
alter table public.activity_log add column if not exists items jsonb;

-- пачка «Отметить все»: одна функция на всех роботов с галочками (оригиналы, счета на оплату, доверенности)
-- security definer: пишет в журнал и читает отметки до изменения. Доступ к событию проверяется сразу, до любого чтения и записи
-- (те же условия, что у set_event_mark: участник фирмы с правом отмечать, робот ему виден, отчёт не заменён свежим);
-- set_event_mark ещё раз проверяет каждый пункт (auth.uid() тот же); ошибка на любом пункте — ничего не сохраняется и в журнал ничего не пишется.
create or replace function public.set_event_marks(p_event uuid, p_keys text[], p_done boolean)
 returns integer language plpgsql security definer set search_path to '' as $f$
declare k text; n int := 0; ch text[]; c int; e record; uid uuid := auth.uid(); its jsonb; blk text; w text; lbl text;
begin
  if coalesce(array_length(p_keys, 1), 0) > 5000 then
    raise exception 'Слишком много строк за один раз' using errcode = '22023';
  end if;
  select ev.id, ev.company_id, ev.robot_id, ev.superseded_at into e from public.events ev where ev.id = p_event;
  if e.id is null then raise exception 'Сообщение не найдено'; end if;
  if uid is null or not private.has_role(e.company_id, array['owner','chief_accountant','operator_1c','service']::public.member_role[])
     or not private.sees_robot(e.company_id, e.robot_id) then raise exception 'Нет прав отмечать'; end if;
  if e.superseded_at is not null then raise exception 'Есть свежая проверка — отмечайте в ней'; end if;
  -- какие пункты действительно изменятся (уже отмеченное не отмечается второй раз — как у одиночной галочки)
  select coalesce(array_agg(q.x order by q.o), '{}') into ch
    from (select x, min(o) o from unnest(coalesce(p_keys, '{}')) with ordinality u(x, o) where x is not null and x <> '' group by x) q
   where exists (select 1 from public.event_marks m where m.event_id = p_event and m.item_key = q.x) is distinct from p_done;
  c := coalesce(array_length(ch, 1), 0);
  if c > 1 then perform set_config('esep.bulk_mark', '1', true); end if;
  for k in select distinct x from unnest(coalesce(p_keys, '{}')) x where x is not null and x <> '' loop
    perform public.set_event_mark(p_event, k, p_done);
    n := n + 1;
  end loop;
  if c > 1 then
    perform set_config('esep.bulk_mark', '', true);
    select ev.company_id, ev.title, ev.details, r.name rname, r.code rcode into e
      from public.events ev left join public.robots r on r.id = ev.robot_id where ev.id = p_event;
    -- список для «Показать документы»: № · дата · контрагент — из отчёта робота по ключу; пункта нет в отчёте — подпись пункта
    -- (private.item_label, если она есть в базе; нет — сам ключ: запрос собирается строкой, чтобы без неё функция не падала)
    lbl := case when to_regprocedure('private.item_label(jsonb,text)') is not null then 'private.item_label($1, u.k)' else 'u.k' end;
    execute format($q$select jsonb_agg(case when it.x is null then jsonb_build_object('key', %s)
                          else jsonb_strip_nulls(jsonb_build_object('num', it.x->>'number', 'date', it.x->>'date',
                                 'who', coalesce(it.x->>'contractor', it.x->>'title', it.x->>'name'))) end order by u.o)
      from unnest($2) with ordinality u(k, o)
      left join lateral (select x from jsonb_array_elements(case when jsonb_typeof($1->'items') = 'array' then $1->'items' else '[]'::jsonb end) x
                          where x->>'key' = u.k limit 1) it on true$q$, lbl) into its using e.details, ch;
    -- блок «Журнала отсутствующих оригиналов» — если все отмеченные из одного блока (как в кабинете: mdOf / MD_BLK)
    if e.rcode = 'missing_docs' then
      select case when count(distinct b) = 1 and count(*) = c then min(b) end into blk
        from (select coalesce(nullif(x->>'blk', ''), case when x->>'doc' = 'Поступление' then 'rec' else 'real' end) b
                from unnest(ch) u(k)
                join lateral (select x from jsonb_array_elements(case when jsonb_typeof(e.details->'items') = 'array' then e.details->'items' else '[]'::jsonb end) x
                               where x->>'key' = u.k limit 1) it on true) q;
      blk := case blk when 'real' then 'Реализации' when 'rec' then 'Поступления' when 'bank' then 'Банки' when 'eavr' then 'Документы с ЭАВР' end;
    end if;
    w := case when c % 10 = 1 and c % 100 <> 11 then 'документ' when c % 10 between 2 and 4 and c % 100 not between 12 and 14 then 'документа' else 'документов' end;
    insert into public.activity_log(actor, company_id, kind, text, n, items)
    select uid, e.company_id, case when p_done then 'mark' else 'unmark' end,
           case when p_done then 'Отметил(а) отработанными: ' else 'Снял(а) отметку «отработано»: ' end || c || ' ' || w
             || ' — «' || coalesce(e.rname, e.title, 'отчёт робота') || '»' || coalesce(', ' || blk, ''),
           c, its
     where uid is not null and (e.company_id is null or exists (select 1 from public.companies where id = e.company_id));
  end if;
  return n;
end $f$;

revoke all on function public.set_event_marks(uuid, text[], boolean) from public, anon, authenticated, service_role;
grant execute on function public.set_event_marks(uuid, text[], boolean) to authenticated, service_role;

do $$
declare d text; d2 text; err text; o regprocedure; ok boolean := true;
begin
  -- 1. триггер одиночной галочки: при пачке молчит (строку пишет set_event_marks)
  o := to_regprocedure('private.act_marks()');
  if o is null then err := coalesce(err || '; ', '') || 'нет функции private.act_marks()';
  else
    d := pg_get_functiondef(o);
    if position('esep.bulk_mark' in d) = 0 then
      d2 := regexp_replace(d, '(if\s+auth\.uid\(\)\s+is\s+null\s+then\s+return\s+r;\s*end\s+if;)',
        E'\\1\n  if current_setting(''esep.bulk_mark'', true) = ''1'' then return r; end if;   -- «Отметить все»: одна строка на пачку пишет set_event_marks');
      if d2 = d then err := coalesce(err || '; ', '') || 'act_marks: не найдена опора «if auth.uid() is null then return r; end if;»';
      else begin execute d2; exception when others then err := coalesce(err || '; ', '') || 'act_marks: ' || sqlerrm; end; end if;
    end if;
  end if;

  -- 2. activity_list: n и items для пачки
  o := to_regprocedure('public.activity_list(uuid,uuid,date,date,integer)');
  if o is null then err := coalesce(err || '; ', '') || 'нет функции activity_list(uuid,uuid,date,date,integer)';
  else
    d := pg_get_functiondef(o);
    if position('''items'', a.items' in d) = 0 then
      d2 := regexp_replace(d, '(''me''\s*,\s*coalesce\(\s*a\.actor\s*=\s*auth\.uid\(\)\s*,\s*false\s*\)\s*\))',
        '\1 || case when a.n is not null then jsonb_build_object(''n'', a.n, ''items'', a.items) else ''{}''::jsonb end');
      if d2 = d then err := coalesce(err || '; ', '') || 'activity_list: не найдена опора «''me'', coalesce(a.actor = auth.uid(), false))»';
      else begin execute d2; exception when others then err := coalesce(err || '; ', '') || 'activity_list: ' || sqlerrm; end; end if;
    end if;
  end if;

  -- 3. my_done_stats: отметки — сумма документов (строка пачки = n документов)
  o := to_regprocedure('public.my_done_stats(date,date)');
  if o is null then err := coalesce(err || '; ', '') || 'нет функции my_done_stats(date,date)';
  else
    d := pg_get_functiondef(o);
    if position('coalesce(a.n, 1) w' in d) = 0 then
      d2 := regexp_replace(d, 'select\s+a\.actor\s*,\s*a\.kind\s+from\s+public\.activity_log\s+a\s*,\s*me', 'select a.actor, a.kind, coalesce(a.n, 1) w from public.activity_log a, me');
      d2 := regexp_replace(d2, 'greatest\(\s*count\(\*\)\s+filter\s*\(\s*where\s+a\.kind\s*=\s*''mark''\s*\)\s*-\s*count\(\*\)\s+filter\s*\(\s*where\s+a\.kind\s*=\s*''unmark''\s*\)\s*,\s*0\s*\)',
        'greatest(coalesce(sum(a.w) filter (where a.kind = ''mark''), 0) - coalesce(sum(a.w) filter (where a.kind = ''unmark''), 0), 0)');
      if position('coalesce(a.n, 1) w' in d2) = 0 or position('sum(a.w) filter (where a.kind = ''mark'')' in d2) = 0 then
        err := coalesce(err || '; ', '') || 'my_done_stats: не найдены опоры «select a.actor, a.kind from public.activity_log a, me» / «greatest(count(*) filter … ''mark'' …)»';
      else begin execute d2; exception when others then err := coalesce(err || '; ', '') || 'my_done_stats: ' || sqlerrm; end; end if;
    end if;
  end if;

  -- 4. notify_digest_data (вечерняя сводка «кто что сделал»): отметки — сумма документов
  o := to_regprocedure('public.notify_digest_data(uuid,text)');
  if o is null then err := coalesce(err || '; ', '') || 'нет функции notify_digest_data(uuid,text)';
  else
    d := pg_get_functiondef(o);
    if position('sum(coalesce(a.n, 1)) filter (where a.kind = ''mark'')' in d) = 0 then
      d2 := regexp_replace(d, '''marks''\s*,\s*count\(\*\)\s+filter\s*\(\s*where\s+a\.kind\s*=\s*''mark''\s*\)',
        '''marks'', coalesce(sum(coalesce(a.n, 1)) filter (where a.kind = ''mark''), 0)');
      if d2 = d then err := coalesce(err || '; ', '') || 'notify_digest_data: не найдена опора «''marks'', count(*) filter (where a.kind = ''mark'')»';
      else begin execute d2; exception when others then err := coalesce(err || '; ', '') || 'notify_digest_data: ' || sqlerrm; end; end if;
    end if;
  end if;
  -- права не меняются: create or replace их сохраняет

  -- проверка итога по факту (нет функции — тоже след, файл не падает)
  o := to_regprocedure('private.act_marks()');
  ok := o is not null and position('esep.bulk_mark' in pg_get_functiondef(o)) > 0;
  o := to_regprocedure('public.activity_list(uuid,uuid,date,date,integer)');
  ok := ok and o is not null and position('''items'', a.items' in pg_get_functiondef(o)) > 0;
  o := to_regprocedure('public.my_done_stats(date,date)');
  ok := ok and o is not null and position('coalesce(a.n, 1) w' in pg_get_functiondef(o)) > 0;
  o := to_regprocedure('public.notify_digest_data(uuid,text)');
  ok := ok and o is not null and position('sum(coalesce(a.n, 1)) filter (where a.kind = ''mark'')' in pg_get_functiondef(o)) > 0;
  if not ok then
    insert into private.settings (k, v) values ('schema_warn:activity_bulk_marks',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261211_activity_bulk_marks.sql: ' || coalesce(err, 'правки нет в теле функции'))
    on conflict (k) do update set v = excluded.v;
    raise notice 'activity_bulk_marks: %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:activity_bulk_marks';
  end if;
end $$;
