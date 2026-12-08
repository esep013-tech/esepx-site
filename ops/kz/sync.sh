#!/bin/bash
# Синхронизация сервера db.esepx.kz с GitHub (как раньше выкладка в Supabase), раз в 2 минуты из cron:
#  1) SQL: новые файлы supabase/migrations/*.sql применяются один раз (учёт в private.kz_migrations);
#     при ошибке — стоп, функции не обновляются;
#  2) серверные функции: supabase/functions/* -> /opt/esep-db/volumes/functions;
#  3) сам этот скрипт обновляется из репозитория (атомарно, со следующего запуска).
# Учёт миграций заполняет move.sh при переносе базы (данные уже со всеми миграциями).
set -uo pipefail
cd /opt/esep-db || exit 1
BR=$(cat .sync-branch 2>/dev/null || echo main)
exec 9>/run/esep-sync.lock; flock -n 9 || exit 0
[ -f .sync-off ] && exit 0
P=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)
pgq(){ docker exec -e PGPASSWORD="$P" supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -At -v ON_ERROR_STOP=1 -c "$1"; }
SHA=$(curl -fsS -m 20 "https://api.github.com/repos/esep013-tech/esepx-site/commits/$BR" -H 'Accept: application/vnd.github.sha') || exit 0
[ "$SHA" = "$(cat .sync-sha 2>/dev/null)" ] && exit 0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
curl -fsSL -m 120 "https://codeload.github.com/esep013-tech/esepx-site/tar.gz/$SHA" | tar -xz -C "$T" || exit 1
R=$(ls -d "$T"/*)
# 1) миграции
[ "$(pgq "select to_regclass('private.kz_migrations') is not null")" = t ] || { echo "$(date -Is) нет private.kz_migrations — учёт миграций не заполнен, синхронизация остановлена"; exit 1; }
for m in $(ls "$R"/supabase/migrations/*.sql 2>/dev/null | LC_ALL=C sort); do n=$(basename "$m"); q=${n//\'/\'\'}
  done_=$(pgq "select count(*) from private.kz_migrations where name='$q'") || { echo "$(date -Is) не удалось проверить $n — стоп"; exit 1; }
  [ "$done_" = 1 ] && continue
  if docker exec -i -e PGPASSWORD="$P" supabase-db psql -h 127.0.0.1 -U postgres -d postgres -v ON_ERROR_STOP=1 -q --single-transaction < "$m"; then
    pgq "insert into private.kz_migrations(name) values ('$q')" >/dev/null || { echo "$(date -Is) SQL $n применён, но не отмечен — стоп"; exit 1; }
    echo "$(date -Is) SQL $n применён"
  else echo "$(date -Is) ОШИБКА SQL $n — остановлено, функции не обновлены"; exit 1; fi
done
# 2) общие файлы из корня репозитория, которые импортируют функции (../../../calc-core.js) -> functions/_root
mkdir -p volumes/functions/_root; for g in calc-core.js; do [ -f "$R/$g" ] && cp "$R/$g" "volumes/functions/_root/$g"; done
for f in "$R"/supabase/functions/*; do n=$(basename "$f")
  case "$n" in schema-export|test-bootstrap|test-odata|main|kz-env|_root) continue;; esac
  Wf="$T/fn-$n"; cp -r "$f" "$Wf"
  grep -rl "\.\./\.\./\.\./" "$Wf" 2>/dev/null | xargs -r sed -i "s#'\.\./\.\./\.\./#'../_root/#g"
  if ! diff -rq "$Wf" "volumes/functions/$n" >/dev/null 2>&1; then rm -rf "volumes/functions/$n"; cp -r "$Wf" "volumes/functions/$n"; echo "$(date -Is) функция $n обновлена ($SHA)"; fi
done
echo "$SHA" > .sync-sha
# 3) самообновление: новая версия кладётся рядом и заменяет файл атомарно (mv), текущий запуск дочитывает старую
NEW="$R/ops/kz/sync.sh"
if [ -f "$NEW" ] && ! cmp -s "$NEW" "$0" && bash -n "$NEW"; then cp "$NEW" "$0.new" && chmod 700 "$0.new" && mv -f "$0.new" "$0" && echo "$(date -Is) esep-sync обновлён"; fi
