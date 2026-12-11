#!/bin/bash
# Синхронизация сервера db.esepx.kz с GitHub (как раньше выкладка в Supabase), раз в 2 минуты из cron:
#  1) SQL: новые файлы supabase/migrations/*.sql применяются один раз (учёт в private.kz_migrations);
#     при ошибке — стоп, функции не обновляются;
#  2) серверные функции: supabase/functions/* -> /opt/esep-db/volumes/functions;
#  3) локальные копии серверных команд: ops/kz/*.sh и *.pem -> /opt/esep-db/ops/ (запуск: bash /opt/esep-db/ops/<x>.sh);
#  4) сам этот скрипт обновляется из репозитория (атомарно, со следующего запуска; прежний — в <скрипт>.bak).
# Доступ к GitHub (по порядку):
#  - ключ /opt/esep-db/.gh-deploy (deploy key «только чтение», создаёт ops/kz/gh-key.sh) — git по ssh в зеркало /opt/esep-db/repo.git,
#    файлы — git archive из него;
#  - запасной: токен /opt/esep-db/.gh-token (ops/kz/gh-token.sh) — api.github.com, токен передаётся curl через stdin (-K -);
#  - ни того ни другого — анонимно через api.github.com (пока репозиторий публичный).
# Учёт миграций заполняет move.sh при переносе базы (данные уже со всеми миграциями).
set -uo pipefail
cd /opt/esep-db || exit 1
BR=$(cat .sync-branch 2>/dev/null || echo main)
exec 9>/run/esep-sync.lock; flock -n 9 || exit 0
[ -f .sync-off ] && exit 0
P=$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)
pgq(){ docker exec -e PGPASSWORD="$P" supabase-db psql -h 127.0.0.1 -U supabase_admin -d postgres -At -v ON_ERROR_STOP=1 -c "$1"; }
API=https://api.github.com/repos/esep013-tech/esepx-site
# curl к GitHub: с токеном из файла (заголовок через stdin), без файла — анонимно
ghc(){ local k; k=$(tr -cd 'A-Za-z0-9_' 2>/dev/null < .gh-token)
  if [ -n "$k" ]; then printf 'header = "Authorization: Bearer %s"\n' "$k" | curl -K - "$@"; else curl "$@"; fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/src"
# нет доступа (ключ не добавлен в GitHub, токен истёк, репозиторий закрыт) — одна строка в журнал на каждый файл-отметку, не чаще раза в час
warn1h(){ [ -n "$(find "$1" -mmin -60 2>/dev/null)" ] || { touch "$1"; echo "$(date -Is) $2 — проверьте: bash /opt/esep-db/ops/gh-key.sh --check"; }; }
SHA=""
if [ -s .gh-deploy ] && [ -s .gh-ssh-config ]; then
  export GIT_SSH_COMMAND="ssh -F /opt/esep-db/.gh-ssh-config"
  [ -d repo.git ] || ( umask 077; git init -q --bare repo.git ) || exit 1; chmod 700 repo.git
  if timeout 120 git -C repo.git fetch -q --depth 1 github-esep:esep013-tech/esepx-site.git "+refs/heads/$BR:refs/heads/$BR" 2>"$T/err"; then
    rm -f .sync-noaccess-key; SHA=$(git -C repo.git rev-parse --verify -q "refs/heads/$BR") || exit 0
  else
    # ключ ещё не добавлен в GitHub или нет связи — пробуем без ключа (пока репозиторий публичный, это работает)
    grep -qiE 'denied|not found|could not read' "$T/err" && warn1h .sync-noaccess-key "нет доступа к GitHub по ключу (git fetch) — беру без ключа"
  fi
fi
if [ -n "$SHA" ]; then
  [ "$SHA" = "$(cat .sync-sha 2>/dev/null)" ] && [ -d ops ] && exit 0
  mkdir "$T/src/esepx-site"; git -C repo.git archive "$SHA" | tar -x -C "$T/src/esepx-site" || exit 1
  git -C repo.git gc --auto -q 2>/dev/null
else
  H=$(ghc -sS -m 20 -o "$T/sha" -w '%{http_code}' "$API/commits/$BR" -H 'Accept: application/vnd.github.sha') || exit 0
  case "$H" in
    200) rm -f .sync-noaccess ;;
    401|403|404) warn1h .sync-noaccess "нет доступа к GitHub (HTTP $H)"; exit 0 ;;
    *) exit 0 ;;
  esac
  SHA=$(tr -cd '0-9a-f' < "$T/sha"); [ ${#SHA} = 40 ] || exit 0
  [ "$SHA" = "$(cat .sync-sha 2>/dev/null)" ] && [ -d ops ] && exit 0
  # архив — через api.github.com (с токеном); -L уводит на codeload, туда curl заголовок не передаёт (у ссылки свой временный ключ)
  ghc -fsSL -m 120 "$API/tarball/$SHA" | tar -xz -C "$T/src" || exit 1
fi
R=$(ls -d "$T"/src/*)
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
# 3) локальные копии серверных команд (вместо curl … | bash с GitHub)
install -d -m 700 ops; for g in "$R"/ops/kz/*.sh "$R"/ops/kz/*.pem; do [ -f "$g" ] || continue
  cmp -s "$g" "ops/$(basename "$g")" || { cp "$g" "ops/$(basename "$g").new" && chmod 700 "ops/$(basename "$g").new" && mv -f "ops/$(basename "$g").new" "ops/$(basename "$g")"; }; done
# 4) самообновление: новая версия кладётся рядом и заменяет файл атомарно (mv), текущий запуск дочитывает старую
NEW="$R/ops/kz/sync.sh"
if [ -f "$NEW" ] && ! cmp -s "$NEW" "$0" && bash -n "$NEW"; then cp -p "$0" "$0.bak"; cp "$NEW" "$0.new" && chmod 700 "$0.new" && mv -f "$0.new" "$0" && echo "$(date -Is) esep-sync обновлён"; fi
