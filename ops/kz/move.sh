#!/bin/bash
# Перенос базы из облака Supabase на сервер db.esepx.kz.
#   curl -fsSL test.esepx.kz/kz-move.sh | bash -s test   — тестовая база esep-test
#   curl -fsSL test.esepx.kz/kz-move.sh | bash -s prod   — основная база esep-cabinet
# Спрашивает пароль базы проекта Supabase (вводится вслепую, никуда не сохраняется).
# Старая база на сервере перед загрузкой сохраняется в /opt/esep-backup.
set -uo pipefail
main(){
WHICH="${1:-}"
case "$WHICH" in
  test) REF=ovupvwfxkueisrdputys; ANON_SRC='test' ;;
  prod) REF=tmmzufjavpczqgyxbgeh; ANON_SRC='prod' ;;
  *) echo "Укажите test или prod"; exit 1 ;;
esac
DIR=/opt/esep-db; cd "$DIR"
LOG=/opt/esep-backup/move-$WHICH-$(date +%F-%H%M).log; mkdir -p /opt/esep-backup; : > "$LOG"
BRANCH=main; [ "$WHICH" = test ] && BRANCH=test
REPO_SHA="${REPO_SHA:-$BRANCH}"
NEW_URL="https://db.esepx.kz"
OLD_URL="https://$REF.supabase.co"
say(){ printf '\n\033[1;35m== %s\033[0m\n' "$*" | tee -a "$LOG"; }
export LPW="$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)"
PG="docker exec -i -e PGPASSWORD=$LPW supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -v ON_ERROR_STOP=0 -q"
PGP="docker exec -i -e PGPASSWORD=$LPW supabase-db psql -h 127.0.0.1 -U postgres -d postgres -v ON_ERROR_STOP=0 -q"
pgp(){ docker exec -e PGPASSWORD="$LPW" supabase-db psql -h 127.0.0.1 -U postgres -d postgres -At -c "$1"; }
pgq(){ docker exec -e PGPASSWORD="$LPW" supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -At -c "$1"; }
# ночная копия — тем же способом входа
cat > /usr/local/bin/esep-backup <<'SH'
#!/bin/sh
set -e
cd /opt/esep-db
P=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)
f=/opt/esep-backup/esep-$(date +%F-%H%M).sql.gz
docker exec -e PGPASSWORD="$P" supabase-db pg_dumpall -h 127.0.0.1 -U supabase_admin | gzip > "$f.part" && mv "$f.part" "$f"
find /opt/esep-backup -name 'esep-*.sql.gz' -mtime +14 -delete
SH
chmod 700 /usr/local/bin/esep-backup

say "1/8 Пароль базы проекта ($WHICH)"
printf 'Пароль базы Supabase (%s), затем Enter: ' "$WHICH"
read -rs DBPASS < /dev/tty; echo
SRC=""
for H in aws-0-eu-central-1.pooler.supabase.com aws-1-eu-central-1.pooler.supabase.com; do
  if docker run --rm -e PGPASSWORD="$DBPASS" postgres:17 psql "host=$H port=5432 user=postgres.$REF dbname=postgres sslmode=require" -Atc 'select 1' >/dev/null 2>>"$LOG"; then SRC="$H"; break; fi
done
[ -n "$SRC" ] || { echo "Не удалось подключиться: проверьте пароль базы и запустите снова."; exit 1; }
echo "Подключилась к облаку ($SRC)." | tee -a "$LOG"
DUMP(){ docker run --rm -e PGPASSWORD="$DBPASS" postgres:17 pg_dump "host=$SRC port=5432 user=postgres.$REF dbname=postgres sslmode=require" "$@"; }
SQLSRC(){ docker run --rm -e PGPASSWORD="$DBPASS" postgres:17 psql "host=$SRC port=5432 user=postgres.$REF dbname=postgres sslmode=require" -At -c "$1"; }

say "2/8 Копия того, что сейчас на сервере"
/usr/local/bin/esep-backup && echo "сохранено в /opt/esep-backup" | tee -a "$LOG"

say "3/8 Выгрузка из облака"
W=/opt/esep-backup/move-$WHICH; rm -rf "$W"; mkdir -p "$W"; chmod 700 "$W"
DUMP --schema-only --no-owner -n public -n private > "$W/schema.sql" 2>>"$LOG" || { echo "ошибка выгрузки схемы"; exit 1; }
DUMP --data-only --no-owner -n public -n private > "$W/data.sql" 2>>"$LOG" || { echo "ошибка выгрузки данных"; exit 1; }
DUMP --data-only --no-owner -t auth.users -t auth.identities -t storage.buckets -t storage.objects > "$W/auth.sql" 2>>"$LOG" || { echo "ошибка выгрузки пользователей"; exit 1; }
SQLSRC "select jobname||chr(9)||schedule||chr(9)||replace(command,chr(10),' ') from cron.job order by jobid" > "$W/cron.tsv" 2>>"$LOG"
SQLSRC "select schemaname||'.'||tablename from pg_publication_tables where pubname='supabase_realtime'" > "$W/realtime.txt" 2>>"$LOG"
unset DBPASS
echo "схема $(wc -l < "$W/schema.sql") строк, данные $(du -h "$W/data.sql" | cut -f1), задания: $(wc -l < "$W/cron.tsv")" | tee -a "$LOG"

say "4/8 Очистка базы на сервере"
pgq "select count(*) from cron.job" >/dev/null 2>&1 && pgq "select cron.unschedule(jobid) from cron.job" >/dev/null 2>>"$LOG"
$PG >>"$LOG" 2>&1 <<'SQL'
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
delete from auth.identities; delete from auth.users;
SQL

say "5/8 Загрузка схемы и данных"
grep -v -E '^(CREATE SCHEMA public;|COMMENT ON SCHEMA public )' "$W/schema.sql" | $PG >>"$LOG" 2>&1
{ echo "set session_replication_role = replica;"; cat "$W/auth.sql" "$W/data.sql"; echo "set session_replication_role = origin;"; } | $PG >>"$LOG" 2>&1
# владелец объектов — postgres, как в облаке
$PG >>"$LOG" 2>&1 <<'SQL'
alter schema private owner to postgres;
do $$ declare r record; begin
  for r in select n.nspname s, c.relname t from pg_class c join pg_namespace n on n.oid=c.relnamespace
           where n.nspname in ('public','private') and c.relowner='supabase_admin'::regrole and c.relkind in ('r','v','S','m','p')
             and not exists (select 1 from pg_depend d where d.classid='pg_class'::regclass and d.objid=c.oid and d.deptype in ('e','a','i'))
           order by case c.relkind when 'p' then 0 when 'm' then 1 when 'r' then 2 when 'v' then 3 else 4 end loop
    execute format('alter table %I.%I owner to postgres', r.s, r.t);
  end loop;
  for r in select n.nspname s, p.proname f, pg_get_function_identity_arguments(p.oid) a from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname in ('public','private') and p.proowner='supabase_admin'::regrole
             and not exists (select 1 from pg_depend d where d.classid='pg_proc'::regclass and d.objid=p.oid and d.deptype='e') loop
    execute format('alter routine %I.%I(%s) owner to postgres', r.s, r.f, r.a);
  end loop;
  for r in select n.nspname s, t.typname y from pg_type t join pg_namespace n on n.oid=t.typnamespace
           where n.nspname in ('public','private') and t.typowner='supabase_admin'::regrole and t.typrelid=0
             and not exists (select 1 from pg_type el where el.oid=t.typelem and el.typarray=t.oid)
             and not exists (select 1 from pg_depend d where d.classid='pg_type'::regclass and d.objid=t.oid and d.deptype='e') loop
    execute format('alter type %I.%I owner to postgres', r.s, r.y);
  end loop;
end $$;
SQL
while read -r t; do [ -n "$t" ] && pgq "alter publication supabase_realtime add table $t" >/dev/null 2>>"$LOG"; done < "$W/realtime.txt"
# адрес функций и прямые ссылки на облако -> db.esepx.kz
$PG >>"$LOG" 2>&1 <<SQL
update private.settings set v = '$NEW_URL/functions/v1' where k = 'functions_url';
do \$\$ declare r record; d text; begin
  for r in select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname in ('public','private') and p.prokind='f' and pg_get_functiondef(p.oid) like '%$OLD_URL%' loop
    d := replace(pg_get_functiondef(r.oid), '$OLD_URL', '$NEW_URL'); execute d;
  end loop; end \$\$;
SQL

say "6/8 Расписания (cron)"
while IFS=$'\t' read -r name sched cmd; do
  [ -n "$name" ] || continue
  { pgp "select cron.schedule(\$n\$$name\$n\$, \$s\$$sched\$s\$, \$c\$$cmd\$c\$)" || pgq "select cron.schedule(\$n\$$name\$n\$, \$s\$$sched\$s\$, \$c\$$cmd\$c\$)"; } >/dev/null 2>>"$LOG"
done < "$W/cron.tsv"
echo "заданий на сервере: $(pgq 'select count(*) from cron.job')" | tee -a "$LOG"

say "7/8 Серверные функции из репозитория ($REPO_SHA)"
T=$(mktemp -d); curl -fsSL "https://codeload.github.com/esep013-tech/esepx-site/tar.gz/$REPO_SHA" | tar -xz -C "$T"
SRCF=$(ls -d "$T"/*/supabase/functions)
for f in "$SRCF"/*; do n=$(basename "$f"); case "$n" in schema-export|test-bootstrap|test-odata|main|kz-env) continue;; esac
  rm -rf "volumes/functions/$n"; cp -r "$f" "volumes/functions/$n"
  grep -rl "\.\./\.\./\.\./" "volumes/functions/$n" 2>/dev/null | xargs -r sed -i "s#'\.\./\.\./\.\./#'../_root/#g"; done
mkdir -p volumes/functions/_root; cp "$(dirname "$SRCF")/../calc-core.js" volumes/functions/_root/ 2>/dev/null || true
rm -rf "$T"
# секреты функций: только на основной базе, из временной таблицы private.kz_env
if [ "$WHICH" = prod ] && [ "$(pgq "select to_regclass('private.kz_env') is not null")" = t ]; then
  pgq "select k||'='||v from private.kz_env order by k" > .env.functions; chmod 600 .env.functions
  pgq "drop table private.kz_env" >/dev/null
  echo "секретов функций перенесено: $(wc -l < .env.functions)" | tee -a "$LOG"
else
  touch .env.functions; chmod 600 .env.functions
fi
grep -q 'env_file' docker-compose.esep.yml || cat >> docker-compose.esep.yml <<'YML'
  functions:
    env_file: [.env.functions]
YML
sh run.sh recreate functions >>"$LOG" 2>&1 || true

say "Синхронизация с GitHub (ветка $BRANCH)"
curl -fsSL "https://raw.githubusercontent.com/esep013-tech/esepx-site/$BRANCH/ops/kz/sync.sh" -o /usr/local/bin/esep-sync 2>>"$LOG" || curl -fsSL "https://raw.githubusercontent.com/esep013-tech/esepx-site/dev/kz-server/ops/kz/sync.sh" -o /usr/local/bin/esep-sync
chmod 700 /usr/local/bin/esep-sync
echo "$BRANCH" > /opt/esep-db/.sync-branch
/usr/local/bin/esep-sync --seed >>"$LOG" 2>&1
echo '*/2 * * * * root /usr/local/bin/esep-sync >> /var/log/esep-sync.log 2>&1' > /etc/cron.d/esep-sync
echo "раз в 2 минуты сервер берёт из GitHub ($BRANCH) серверные функции и новые SQL-миграции" | tee -a "$LOG"

if [ "$WHICH" = prod ]; then
  say "Почта для писем кабинета (info@esepx.kz через hoster.kz, как в облаке)"
  printf 'Пароль почтового ящика info@esepx.kz, затем Enter (Enter без пароля — пропустить): '
  read -rs SMTPPW < /dev/tty; echo
  if [ -n "$SMTPPW" ]; then
    setenv(){ if grep -q "^$1=" .env; then sed -i "s|^$1=.*$|$1=$2|" .env; else echo "$1=$2" >> .env; fi; }
    setenv SMTP_ADMIN_EMAIL info@esepx.kz; setenv SMTP_HOST apkz1.hoster.kz; setenv SMTP_PORT 465
    setenv SMTP_USER info@esepx.kz; setenv SMTP_SENDER_NAME ESEP
    grep -v '^SMTP_PASS=' .env > .env.tmp && printf 'SMTP_PASS=%s\n' "$SMTPPW" >> .env.tmp && mv .env.tmp .env && chmod 600 .env
    unset SMTPPW
    E="https://raw.githubusercontent.com/esep013-tech/esepx-site/main/supabase/email"
    grep -q 'GOTRUE_MAILER_TEMPLATES_INVITE' docker-compose.esep.yml || cat >> docker-compose.esep.yml <<YML
  auth:
    environment:
      GOTRUE_MAILER_TEMPLATES_INVITE: $E/invite.html
      GOTRUE_MAILER_TEMPLATES_CONFIRMATION: $E/confirmation.html
      GOTRUE_MAILER_TEMPLATES_MAGIC_LINK: $E/magic_link.html
      GOTRUE_MAILER_TEMPLATES_RECOVERY: $E/recovery.html
      GOTRUE_MAILER_TEMPLATES_EMAIL_CHANGE: $E/email_change.html
      GOTRUE_MAILER_SUBJECTS_INVITE: "Приглашение в кабинет ESEP"
      GOTRUE_MAILER_SUBJECTS_CONFIRMATION: "Подтвердите почту — ESEP"
      GOTRUE_MAILER_SUBJECTS_MAGIC_LINK: "Вход в кабинет ESEP"
      GOTRUE_MAILER_SUBJECTS_RECOVERY: "Восстановление доступа — ESEP"
      GOTRUE_MAILER_SUBJECTS_EMAIL_CHANGE: "Подтвердите смену почты — ESEP"
YML
    sh run.sh recreate auth >>"$LOG" 2>&1 || true
    echo "почта настроена" | tee -a "$LOG"
  fi
fi

say "8/8 Проверка"
ERR=$(grep -c -E '^(psql:|ERROR)' "$LOG" || true)
echo "таблиц: $(pgq "select count(*) from pg_tables where schemaname in ('public','private')"), пользователей: $(pgq 'select count(*) from auth.users'), фирм: $(pgq 'select count(*) from public.companies' 2>/dev/null || echo '?')" | tee -a "$LOG"
echo "ошибок при загрузке: $ERR (подробно: $LOG)" | tee -a "$LOG"
# отчёт для Claude (без паролей и ключей, кроме публичного ключа anon — он и так стоит в кабинете)
ANON=$(grep '^ANON_KEY=' .env | cut -d= -f2-)
REPORT=$(printf 'which=%s\n%s\nerrors:\n%s\nanon=%s\n' "$WHICH" "$(tail -n 8 "$LOG")" "$(grep -E '^(psql:|ERROR)' "$LOG" | head -40)" "$ANON")
curl -fsS -m 20 "https://ovupvwfxkueisrdputys.supabase.co/rest/v1/kz_report" \
  -H "apikey: sb_publishable_ACSbHhbubnccDcdCrPjQPg_HtOd-cgp" -H "Content-Type: application/json" -H "Prefer: return=minimal" \
  -d "$(jq -Rs '{txt: .}' <<<"$REPORT")" >/dev/null 2>&1 && echo "Отчёт отправлен Claude." || echo "Отчёт не отправился — пришлите фото экрана."
echo "ГОТОВО ($WHICH)."

}
main "$@" < /dev/null
