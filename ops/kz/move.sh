#!/bin/bash
# Перенос базы из облака Supabase на сервер db.esepx.kz.
#   curl -fsSL test.esepx.kz/kz-move.sh | bash -s test   — тестовая база esep-test
#   curl -fsSL test.esepx.kz/kz-move.sh | bash -s prod   — основная база esep-cabinet
# Спрашивает пароль базы проекта Supabase (вводится вслепую, никуда не сохраняется).
# Перед очисткой — обязательная копия того, что на сервере (без копии перенос не идёт).
# prod: расписания (cron) загружаются выключенными — их включает отдельная миграция после переключения
# кабинета, чтобы облако и сервер не работали одновременно.
set -uo pipefail
main(){
WHICH="${1:-}"
case "$WHICH" in
  test) REF=ovupvwfxkueisrdputys ;;
  prod) REF=tmmzufjavpczqgyxbgeh ;;
  *) echo "Укажите test или prod"; exit 1 ;;
esac
DIR=/opt/esep-db; cd "$DIR" || exit 1
mkdir -p /opt/esep-backup; chmod 700 /opt/esep-backup
LOG=/opt/esep-backup/move-$WHICH-$(date +%F-%H%M).log; : > "$LOG"; chmod 600 "$LOG"
BRANCH=main; [ "$WHICH" = test ] && BRANCH=test
REPO_SHA="${REPO_SHA:-$BRANCH}"
NEW_URL="https://db.esepx.kz"
OLD_URL="https://$REF.supabase.co"
say(){ printf '\n\033[1;35m== %s\033[0m\n' "$*" | tee -a "$LOG"; }
LPW="$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)"
PG(){ docker exec -i -e PGPASSWORD="$LPW" supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -v ON_ERROR_STOP=0 -q; }
pgq(){ docker exec -e PGPASSWORD="$LPW" supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -At -c "$1"; }
# отчёт для Claude: только счётчики и первые слова ошибок, без строк данных; ключ anon публичный (он стоит в кабинете)
report(){
  local ANON ERRS TXT
  ANON=$(grep '^ANON_KEY=' .env | cut -d= -f2-)
  ERRS=$(grep -E '^(psql:[^:]*:[0-9]+: )?ERROR:' "$LOG" | sed -E 's/^psql:[^:]*:[0-9]+: //' | cut -c1-90 | sort | uniq -c | head -30)
  TXT=$(printf 'which=%s\n%s\n%s\nerrors:\n%s\nanon=%s\n' "$WHICH" "$1" "$(grep -E '^(таблиц|схема|копия|учтено|заданий|ошибок|секретов|почта|расписания|ВНИМАНИЕ|СТОП)' "$LOG" | tail -n 14)" "$ERRS" "$ANON")
  curl -fsS -m 20 "https://ovupvwfxkueisrdputys.supabase.co/rest/v1/kz_report" \
    -H "apikey: sb_publishable_ACSbHhbubnccDcdCrPjQPg_HtOd-cgp" -H "Content-Type: application/json" -H "Prefer: return=minimal" \
    -d "$(jq -Rs '{txt: .}' <<<"$TXT")" >/dev/null 2>&1 && echo "Отчёт отправлен Claude." || echo "Отчёт не отправился — пришлите фото экрана."
}
die(){ echo "СТОП: $*" | tee -a "$LOG"; report "СТОП"; exit 1; }

# синхронизация с GitHub на время переноса — выключена (и держим её замок)
rm -f /etc/cron.d/esep-sync; touch .sync-off
exec 9>/run/esep-sync.lock; flock -w 120 9 || die "синхронизация занята, запустите снова через минуту"

# защита от повторного prod: после переключения свежие данные живут только на сервере
if [ "$WHICH" = prod ] && [ -f .prod-live ]; then
  printf 'Основная база уже перенесена %s. Перезаписать её копией из облака? Наберите PEREZAPISAT: ' "$(cat .prod-live)"
  read -r ok < /dev/tty; [ "$ok" = "PEREZAPISAT" ] || die "отменено"
fi

# ночная копия — с проверкой, что выгрузка не упала
cat > /usr/local/bin/esep-backup <<'SH'
#!/bin/bash
set -euo pipefail
cd /opt/esep-db
P=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)
f=/opt/esep-backup/esep-$(date +%F-%H%M).sql.gz
docker exec -e PGPASSWORD="$P" supabase-db pg_dumpall -h 127.0.0.1 -U supabase_admin | gzip > "$f.part"
[ "$(stat -c%s "$f.part")" -gt 1000 ]
mv "$f.part" "$f"
find /opt/esep-backup -name 'esep-*.sql.gz' -mtime +14 -delete
SH
chmod 700 /usr/local/bin/esep-backup
sed -i 's|^30 3 \* \* \* root .*|30 3 * * * root /usr/local/bin/esep-backup|' /etc/cron.d/esep-backup 2>/dev/null || true

say "1/8 Пароль базы проекта ($WHICH)"
printf 'Пароль базы Supabase (%s), затем Enter: ' "$WHICH"
read -rs DBPASS < /dev/tty; echo
SRC=""
for H in aws-0-eu-central-1.pooler.supabase.com aws-1-eu-central-1.pooler.supabase.com; do
  if docker run --rm -e PGPASSWORD="$DBPASS" postgres:17 psql "host=$H port=5432 user=postgres.$REF dbname=postgres sslmode=require" -Atc 'select 1' >/dev/null 2>>"$LOG"; then SRC="$H"; break; fi
done
[ -n "$SRC" ] || die "не удалось подключиться к облаку: проверьте пароль базы и запустите снова"
echo "Подключилась к облаку ($SRC)." | tee -a "$LOG"
CONN="host=$SRC port=5432 user=postgres.$REF dbname=postgres sslmode=require"
DUMP(){ docker run --rm -e PGPASSWORD="$DBPASS" postgres:17 pg_dump "$CONN" "$@"; }
SQLSRC(){ docker run --rm -e PGPASSWORD="$DBPASS" postgres:17 psql "$CONN" -At -v ON_ERROR_STOP=1 -c "$1"; }

say "2/8 Копия того, что сейчас на сервере"
/usr/local/bin/esep-backup || die "копия сервера не сделалась — без копии дальше не идём"
echo "копия сохранена: $(ls -t /opt/esep-backup/esep-*.sql.gz | head -1)" | tee -a "$LOG"

say "3/8 Выгрузка из облака"
W=/opt/esep-backup/move-$WHICH; rm -rf "$W"; mkdir -p "$W"; chmod 700 "$W"
DUMP --schema-only --no-owner -n public -n private > "$W/schema.sql" 2>>"$LOG" || die "ошибка выгрузки схемы"
DUMP --data-only --no-owner -n public -n private > "$W/data.sql" 2>>"$LOG" || die "ошибка выгрузки данных"
DUMP --data-only --no-owner -t auth.users -t auth.identities -t storage.buckets > "$W/auth.sql" 2>>"$LOG" || die "ошибка выгрузки пользователей"
# расписания: готовые SQL-команды (многострочные команды сохраняются как есть)
SQLSRC "select format('select cron.schedule(%L, %L, %L);', jobname, schedule, command) from cron.job order by jobid" > "$W/cron.sql" 2>>"$LOG" || die "ошибка выгрузки расписаний"
SQLSRC "select count(*) from cron.job" > "$W/cron.count" 2>>"$LOG" || die "ошибка выгрузки расписаний"
# правила доступа к хранилищу файлов (storage.objects) — в схемах public/private их нет
SQLSRC "select format('create policy %I on storage.objects as %s for %s to %s%s%s;', policyname, permissive, cmd, array_to_string(roles, ', '), coalesce(' using ('||qual||')',''), coalesce(' with check ('||with_check||')','')) from pg_policies where schemaname='storage' and tablename='objects'" > "$W/storage_policies.sql" 2>>"$LOG" || die "ошибка выгрузки правил хранилища"
SQLSRC "select schemaname||'.'||tablename from pg_publication_tables where pubname='supabase_realtime'" > "$W/realtime.txt" 2>>"$LOG" || die "ошибка выгрузки realtime"
NFILES=$(SQLSRC "select count(*) from storage.objects" 2>>"$LOG")
unset DBPASS
echo "схема $(wc -l < "$W/schema.sql") строк, данные $(du -h "$W/data.sql" | cut -f1), расписания: $(cat "$W/cron.count"), файлов в хранилище: $NFILES" | tee -a "$LOG"
[ "${NFILES:-0}" = 0 ] || echo "ВНИМАНИЕ: в хранилище облака $NFILES файлов — сами файлы этот скрипт не переносит" | tee -a "$LOG"

say "4/8 Очистка базы на сервере"
pgq "select count(cron.unschedule(jobid)) from cron.job" >/dev/null 2>>"$LOG"
PG >>"$LOG" 2>&1 <<'SQL'
drop schema if exists private cascade;
drop schema if exists public cascade;
create schema public;
grant usage on schema public to postgres, anon, authenticated, service_role;
grant all on schema public to postgres, service_role;
alter default privileges in schema public grant all on tables to postgres, anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to postgres, anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to postgres, anon, authenticated, service_role;
create extension if not exists pg_cron;
create extension if not exists pg_net;
set session_replication_role = replica;
delete from storage.objects; delete from storage.buckets;
delete from auth.identities; delete from auth.users;
set session_replication_role = origin;
do $$ declare r record; begin
  for r in select policyname from pg_policies where schemaname='storage' and tablename='objects' loop
    execute format('drop policy %I on storage.objects', r.policyname); end loop; end $$;
SQL

say "5/8 Загрузка схемы и данных"
grep -v -E '^(CREATE SCHEMA public;|COMMENT ON SCHEMA public )' "$W/schema.sql" | PG >>"$LOG" 2>&1
{ echo "set session_replication_role = replica;"; cat "$W/auth.sql" "$W/data.sql"; echo "set session_replication_role = origin;"; } | PG >>"$LOG" 2>&1
PG < "$W/storage_policies.sql" >>"$LOG" 2>&1
# владелец объектов — postgres, как в облаке (каждый объект отдельно, ошибка одного не откатывает остальные)
PG >>"$LOG" 2>&1 <<'SQL'
alter schema private owner to postgres;
do $$ declare r record; begin
  for r in select n.nspname s, c.relname t from pg_class c join pg_namespace n on n.oid=c.relnamespace
           where n.nspname in ('public','private') and c.relowner='supabase_admin'::regrole and c.relkind in ('r','v','S','m','p')
             and not exists (select 1 from pg_depend d where d.classid='pg_class'::regclass and d.objid=c.oid and d.deptype in ('e','a','i'))
           order by case c.relkind when 'p' then 0 when 'm' then 1 when 'r' then 2 when 'v' then 3 else 4 end loop
    begin execute format('alter table %I.%I owner to postgres', r.s, r.t);
    exception when others then raise warning 'owner %.%: %', r.s, r.t, sqlerrm; end;
  end loop;
  for r in select n.nspname s, p.proname f, pg_get_function_identity_arguments(p.oid) a from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname in ('public','private') and p.proowner='supabase_admin'::regrole
             and not exists (select 1 from pg_depend d where d.classid='pg_proc'::regclass and d.objid=p.oid and d.deptype='e') loop
    begin execute format('alter routine %I.%I(%s) owner to postgres', r.s, r.f, r.a);
    exception when others then raise warning 'owner %.%: %', r.s, r.f, sqlerrm; end;
  end loop;
  for r in select n.nspname s, t.typname y from pg_type t join pg_namespace n on n.oid=t.typnamespace
           where n.nspname in ('public','private') and t.typowner='supabase_admin'::regrole and t.typrelid=0
             and not exists (select 1 from pg_type el where el.oid=t.typelem and el.typarray=t.oid)
             and not exists (select 1 from pg_depend d where d.classid='pg_type'::regclass and d.objid=t.oid and d.deptype='e') loop
    begin execute format('alter type %I.%I owner to postgres', r.s, r.y);
    exception when others then raise warning 'owner %.%: %', r.s, r.y, sqlerrm; end;
  end loop;
end $$;
SQL
while read -r t; do [ -n "$t" ] && pgq "alter publication supabase_realtime add table $t" >/dev/null 2>>"$LOG"; done < "$W/realtime.txt"
# адрес функций и прямые ссылки на облако -> db.esepx.kz
PG >>"$LOG" 2>&1 <<SQL
update private.settings set v = '$NEW_URL/functions/v1' where k = 'functions_url';
do \$\$ declare r record; d text; begin
  for r in select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname in ('public','private') and p.prokind='f' and pg_get_functiondef(p.oid) like '%$OLD_URL%' loop
    d := replace(pg_get_functiondef(r.oid), '$OLD_URL', '$NEW_URL'); execute d;
  end loop; end \$\$;
SQL

say "6/8 Расписания (cron)"
docker exec -i -e PGPASSWORD="$LPW" supabase-db psql -h 127.0.0.1 -U postgres -d postgres -v ON_ERROR_STOP=0 -q < "$W/cron.sql" >>"$LOG" 2>&1
if [ "$WHICH" = prod ]; then
  pgq "select count(cron.alter_job(jobid, active := false)) from cron.job" >/dev/null 2>>"$LOG"
  echo "расписания загружены ВЫКЛЮЧЕННЫМИ ($(pgq 'select count(*) from cron.job') из $(cat "$W/cron.count")) — включатся после переключения кабинета" | tee -a "$LOG"
else
  echo "расписания: на сервере $(pgq 'select count(*) from cron.job') из $(cat "$W/cron.count")" | tee -a "$LOG"
fi

say "7/8 Серверные функции из репозитория ($REPO_SHA)"
T=$(mktemp -d)
# код: по ключу сервера (ops/kz/gh-key.sh; git по ssh), иначе через api.github.com — с токеном из .gh-token (заголовок через stdin) или анонимно
if [ -s .gh-deploy ] && [ -s .gh-ssh-config ] && git init -q --bare "$T/r.git" \
   && GIT_SSH_COMMAND="ssh -F $DIR/.gh-ssh-config" timeout 300 git -C "$T/r.git" fetch -q --depth 1 github-esep:esep013-tech/esepx-site.git "$REPO_SHA" 2>>"$LOG"; then
  mkdir "$T/esepx-site"; git -C "$T/r.git" archive FETCH_HEAD | tar -x -C "$T/esepx-site" || die "не распаковался репозиторий"; rm -rf "$T/r.git"
else
  rm -rf "$T/r.git"
  GK=$(tr -cd 'A-Za-z0-9_' 2>/dev/null < .gh-token || true)
  if [ -n "$GK" ]; then printf 'header = "Authorization: Bearer %s"\n' "$GK" | curl -K - -fsSL "https://api.github.com/repos/esep013-tech/esepx-site/tarball/$REPO_SHA"
  else curl -fsSL "https://api.github.com/repos/esep013-tech/esepx-site/tarball/$REPO_SHA"; fi | tar -xz -C "$T" || die "не скачался репозиторий (закрыт? ключ: bash $DIR/ops/gh-key.sh --check)"
  unset GK
fi
RR=$(ls -d "$T"/*)
for f in "$RR"/supabase/functions/*; do n=$(basename "$f"); case "$n" in schema-export|test-bootstrap|test-odata|main|kz-env|_root) continue;; esac
  rm -rf "volumes/functions/$n"; cp -r "$f" "volumes/functions/$n"
  grep -rl "\.\./\.\./\.\./" "volumes/functions/$n" 2>/dev/null | xargs -r sed -i "s#'\.\./\.\./\.\./#'../_root/#g"; done
mkdir -p volumes/functions/_root; cp "$RR/calc-core.js" volumes/functions/_root/ 2>>"$LOG"
# учёт миграций: всё, что есть в репозитории сейчас, в базе уже есть (данные из облака)
pgq "create table if not exists private.kz_migrations(name text primary key, at timestamptz default now())" >/dev/null || die "не создалась таблица учёта миграций"
for m in "$RR"/supabase/migrations/*.sql; do n=$(basename "$m"); q=${n//\'/\'\'}
  pgq "insert into private.kz_migrations(name) values ('$q') on conflict do nothing" >/dev/null || die "не записался учёт миграции $n"; done
echo "учтено миграций: $(pgq 'select count(*) from private.kz_migrations')" | tee -a "$LOG"
[ -f "$RR/ops/kz/sync.sh" ] || die "в репозитории нет ops/kz/sync.sh"
cp "$RR/ops/kz/sync.sh" /usr/local/bin/esep-sync.new
bash -n /usr/local/bin/esep-sync.new || die "esep-sync с ошибкой"
chmod 700 /usr/local/bin/esep-sync.new && mv -f /usr/local/bin/esep-sync.new /usr/local/bin/esep-sync
rm -rf "$T"
# секреты функций (только prod): из временной таблицы private.kz_env, однострочные значения
if [ "$WHICH" = prod ] && [ "$(pgq "select to_regclass('private.kz_env') is not null")" = t ]; then
  # знак $ в значениях docker compose читает как переменную — удваиваем (05.12.2026: ломал секрет UiPath)
  # ONEC_KEY (ключ паролей «Робота» 1С, ops/kz/onec-key.sh) в kz_env нет — сохраняем его, иначе пароли баз станут нечитаемыми
  OK=$(grep '^ONEC_KEY=' .env.functions 2>/dev/null || true)
  # сначала во временный файл: если pgq упадёт, старый .env.functions (и ONEC_KEY в нём) останется целым
  ( umask 077; pgq "select k||'='||replace(v,'\$','\$\$') from private.kz_env where position(chr(10) in v)=0 order by k" > .env.functions.new )
  if [ -n "$OK" ] && ! grep -q '^ONEC_KEY=' .env.functions.new; then printf '%s\n' "$OK" >> .env.functions.new; echo "ONEC_KEY сохранён" | tee -a "$LOG"; fi; unset OK
  chmod 600 .env.functions.new && mv -f .env.functions.new .env.functions
  ML=$(pgq "select string_agg(k, ', ') from private.kz_env where position(chr(10) in v)>0")
  pgq "drop table private.kz_env" >/dev/null
  echo "секретов функций перенесено: $(wc -l < .env.functions)${ML:+; многострочные пропущены: $ML}" | tee -a "$LOG"
elif [ "$WHICH" = prod ]; then
  echo "ВНИМАНИЕ: секретов функций в базе нет (kz-env не запускалась)" | tee -a "$LOG"; touch .env.functions; chmod 600 .env.functions
else
  touch .env.functions; chmod 600 .env.functions
fi
grep -q 'env_file' docker-compose.esep.yml || cat >> docker-compose.esep.yml <<'YML'
  functions:
    env_file: [.env.functions]
YML
sh run.sh recreate functions >>"$LOG" 2>&1 || echo "ВНИМАНИЕ: функции не перезапустились" | tee -a "$LOG"

if [ "$WHICH" = prod ]; then
  say "Почта для писем кабинета (info@esepx.kz через hoster.kz, как в облаке)"
  printf 'Пароль почтового ящика info@esepx.kz, затем Enter (Enter без пароля — пропустить): '
  read -rs SMTPPW < /dev/tty; echo
  if [ -n "$SMTPPW" ]; then
    setenv(){ if grep -q "^$1=" .env; then sed -i "s|^$1=.*$|$1=$2|" .env; else echo "$1=$2" >> .env; fi; }
    setenv SMTP_ADMIN_EMAIL info@esepx.kz; setenv SMTP_HOST apkz1.hoster.kz; setenv SMTP_PORT 465
    setenv SMTP_USER info@esepx.kz; setenv SMTP_SENDER_NAME ESEP
    SP=${SMTPPW//\$/\$\$}; unset SMTPPW
    grep -v '^SMTP_PASS=' .env > .env.tmp && printf 'SMTP_PASS=%s\n' "$SP" >> .env.tmp && mv .env.tmp .env && chmod 600 .env; unset SP
    E="https://esepx.kz/supabase/email"
    grep -q 'GOTRUE_MAILER_TEMPLATES_INVITE' docker-compose.esep.yml || cat >> docker-compose.esep.yml <<YML
  auth:
    environment:
      GOTRUE_MAILER_TEMPLATES_INVITE: $E/invite.html
      GOTRUE_MAILER_TEMPLATES_CONFIRMATION: $E/confirmation.html
      GOTRUE_MAILER_TEMPLATES_MAGIC_LINK: $E/magic_link.html
      GOTRUE_MAILER_TEMPLATES_RECOVERY: $E/recovery.html
      GOTRUE_MAILER_TEMPLATES_EMAIL_CHANGE: $E/email_change.html
      GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION: $E/reauthentication.html
      GOTRUE_MAILER_SUBJECTS_INVITE: "Приглашение в кабинет ESEP"
      GOTRUE_MAILER_SUBJECTS_CONFIRMATION: "Подтвердите почту — ESEP"
      GOTRUE_MAILER_SUBJECTS_MAGIC_LINK: "Вход в кабинет ESEP"
      GOTRUE_MAILER_SUBJECTS_RECOVERY: "Восстановление доступа — ESEP"
      GOTRUE_MAILER_SUBJECTS_EMAIL_CHANGE: "Подтвердите смену почты — ESEP"
      GOTRUE_MAILER_SUBJECTS_REAUTHENTICATION: "Код подтверждения — ESEP"
YML
    if sh run.sh recreate auth >>"$LOG" 2>&1; then echo "почта настроена" | tee -a "$LOG"; else echo "ВНИМАНИЕ: служба входа не перезапустилась" | tee -a "$LOG"; fi
  fi
  date -Is > .prod-live
fi

say "Синхронизация с GitHub (ветка $BRANCH) — включаю"
echo "$BRANCH" > .sync-branch; rm -f .sync-sha .sync-off
echo '*/2 * * * * root /usr/local/bin/esep-sync >> /var/log/esep-sync.log 2>&1' > /etc/cron.d/esep-sync
flock -u 9

say "8/8 Проверка"
# рабочие файлы выгрузки содержат данные и секреты — удаляем; копия сервера до переноса остаётся
rm -rf "$W"
ERR=$(grep -c -E '^(psql:[^:]*:[0-9]+: )?ERROR:' "$LOG" || true)
echo "таблиц: $(pgq "select count(*) from pg_tables where schemaname in ('public','private')"), пользователей: $(pgq 'select count(*) from auth.users'), фирм: $(pgq 'select count(*) from public.companies' 2>/dev/null || echo '?')" | tee -a "$LOG"
echo "ошибок при загрузке: $ERR (подробно: $LOG)" | tee -a "$LOG"
report "ГОТОВО"
echo "ГОТОВО ($WHICH)."
}
main "$@" < /dev/null
