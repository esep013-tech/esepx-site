#!/bin/bash
# Синхронизация сервера db.esepx.kz с GitHub (как раньше выкладка в Supabase):
#  - серверные функции: supabase/functions/* из ветки -> /opt/esep-db/volumes/functions
#  - SQL: новые файлы supabase/migrations/*.sql применяются один раз (учёт в private.kz_migrations)
#  --seed: отметить все текущие миграции применёнными (при первой установке, данные уже из облака)
set -uo pipefail
cd /opt/esep-db
BR=$(cat .sync-branch 2>/dev/null || echo main)
exec 9>/run/esep-sync.lock; flock -n 9 || exit 0
P=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)
pgq(){ docker exec -e PGPASSWORD="$P" supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -At -v ON_ERROR_STOP=1 -c "$1"; }
SHA=$(curl -fsS "https://api.github.com/repos/esep013-tech/esepx-site/commits/$BR" -H 'Accept: application/vnd.github.sha') || exit 0
[ "${1:-}" != "--seed" ] && [ "$SHA" = "$(cat .sync-sha 2>/dev/null)" ] && exit 0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
curl -fsSL "https://codeload.github.com/esep013-tech/esepx-site/tar.gz/$SHA" | tar -xz -C "$T" || exit 1
R=$(ls -d "$T"/*)
# сам скрипт синхронизации: новая версия из репозитория заменяет эту (со следующего запуска)
NEW="$R/ops/kz/sync.sh"; [ -f "$NEW" ] && ! cmp -s "$NEW" "$0" && cp "$NEW" "$0" && chmod 700 "$0" && echo "$(date -Is) esep-sync обновлён"
# общие файлы из корня репозитория, которые импортируют функции (../../../calc-core.js) -> functions/_root
mkdir -p volumes/functions/_root; for g in calc-core.js; do [ -f "$R/$g" ] && cp "$R/$g" "volumes/functions/_root/$g"; done
# функции
for f in "$R"/supabase/functions/*; do n=$(basename "$f")
  case "$n" in schema-export|test-bootstrap|test-odata|main|kz-env) continue;; esac
  W="$T/fn-$n"; cp -r "$f" "$W"
  grep -rl "\.\./\.\./\.\./" "$W" 2>/dev/null | xargs -r sed -i "s#'\.\./\.\./\.\./#'../_root/#g"
  if ! diff -rq "$W" "volumes/functions/$n" >/dev/null 2>&1; then rm -rf "volumes/functions/$n"; cp -r "$W" "volumes/functions/$n"; echo "$(date -Is) функция $n обновлена ($SHA)"; fi
done
# миграции
pgq "create table if not exists private.kz_migrations(name text primary key, at timestamptz default now())" >/dev/null
for m in $(ls "$R"/supabase/migrations/*.sql 2>/dev/null | sort); do n=$(basename "$m")
  [ "$(pgq "select 1 from private.kz_migrations where name='$n'")" = 1 ] && continue
  if [ "${1:-}" = "--seed" ]; then pgq "insert into private.kz_migrations(name) values ('$n')" >/dev/null; continue; fi
  if docker exec -i -e PGPASSWORD="$P" supabase-db psql -h 127.0.0.1 -U postgres -d postgres -v ON_ERROR_STOP=1 -q --single-transaction < "$m"; then
    pgq "insert into private.kz_migrations(name) values ('$n')" >/dev/null; echo "$(date -Is) SQL $n применён"
  else echo "$(date -Is) ОШИБКА SQL $n — остановлено"; exit 1; fi
done
echo "$SHA" > .sync-sha
