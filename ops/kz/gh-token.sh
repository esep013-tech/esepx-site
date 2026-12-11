#!/bin/bash
# Токен GitHub «только чтение» для синхронизации сервера db.esepx.kz с закрытым репозиторием (карточка docs/tasks/2026-12-11-repo-zakryt.md).
# Запуск на сервере под root (консоль hoster.kz):
#   bash /opt/esep-db/ops/gh-token.sh           — ввести (заменить) токен: вводится вслепую, проверяется, пишется в /opt/esep-db/.gh-token (600)
#   bash /opt/esep-db/ops/gh-token.sh --check   — проверка: доступ, срок токена, коммит сервера и main, шаблоны писем, журнал синхронизации
# Токен нигде не печатается и не передаётся в командной строке (curl получает заголовок через stdin).
# Не работающий токен не записывается — прежний остаётся.
set -uo pipefail
main(){
DIR=/opt/esep-db; cd "$DIR" || { echo "Нет $DIR"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "Запустите под root"; exit 1; }
F=.gh-token
API=https://api.github.com/repos/esep013-tech/esepx-site
MAIL=https://esepx.kz/supabase/email
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# запрос commits/<ветка> с токеном $1 (пусто — анонимно); код ответа — на вывод, заголовки — $T/h, коммит — $T/sha
probe(){ local k=$1 br=$2
  if [ -n "$k" ]; then printf 'header = "Authorization: Bearer %s"\n' "$k" | curl -K - -sS -m 20 -D "$T/h" -o "$T/sha" -w '%{http_code}' "$API/commits/$br" -H 'Accept: application/vnd.github.sha'
  else curl -sS -m 20 -D "$T/h" -o "$T/sha" -w '%{http_code}' "$API/commits/$br" -H 'Accept: application/vnd.github.sha'; fi; }
# срок токена GitHub отдаёт в заголовке github-authentication-token-expiration
until_(){ grep -i '^github-authentication-token-expiration:' "$T/h" 2>/dev/null | cut -d: -f2- | tr -d '\r' | sed 's/^ *//'; }

if [ "${1:-}" = --check ]; then
  BR=$(cat .sync-branch 2>/dev/null || echo main)
  K=$(tr -cd 'A-Za-z0-9_' 2>/dev/null < "$F" || true)
  if [ -n "$K" ]; then
    C=$(probe "$K" "$BR"); unset K
    if [ "$C" = 200 ]; then E=$(until_); echo "доступ: по токену — работает${E:+, действует до $E}"
    else echo "доступ: по токену — НЕ работает (HTTP ${C:-нет ответа}). Новый токен: bash $DIR/ops/gh-token.sh"; fi
  else
    C=$(probe "" "$BR")
    [ "$C" = 200 ] && echo "доступ: без токена (анонимно) — работает, пока репозиторий публичный" \
      || echo "доступ: без токена — НЕ работает (HTTP ${C:-нет ответа}). Нужен токен: bash $DIR/ops/gh-token.sh"
  fi
  G=$([ "$C" = 200 ] && tr -cd '0-9a-f' < "$T/sha" | cut -c1-7)
  S=$(cut -c1-7 .sync-sha 2>/dev/null)
  echo "сервер на коммите ${S:-?}, на GitHub $BR ${G:-?}$([ -n "$S" ] && [ "$S" = "$G" ] && echo ' — совпадают')"
  [ -f .sync-off ] && echo "ВНИМАНИЕ: синхронизация выключена (.sync-off)"
  n=0; for f in invite confirmation magic_link recovery email_change reauthentication; do
    curl -fsS -m 20 "$MAIL/$f.html" 2>/dev/null | grep '{{ *\.' >/dev/null && n=$((n+1)); done
  echo "шаблоны писем с esepx.kz: доступны $n из 6"
  if grep -q 'raw.githubusercontent.com' docker-compose.esep.yml 2>/dev/null; then echo "письма входа берут шаблоны с GitHub — переключить: bash $DIR/ops/mail.sh"
  elif grep -q "$MAIL" docker-compose.esep.yml 2>/dev/null; then echo "письма входа берут шаблоны с esepx.kz"; fi
  echo "журнал синхронизации: $(tail -n 1 /var/log/esep-sync.log 2>/dev/null || echo 'пусто')"
  exit 0
fi

echo "Вставьте токен GitHub (на экране он не появится) и нажмите Enter:"
read -rs K < /dev/tty; echo
K=$(printf '%s' "$K" | tr -cd 'A-Za-z0-9_')
[ -n "$K" ] || { echo "Пусто — ничего не изменено."; exit 1; }
BR=$(cat .sync-branch 2>/dev/null || echo main)
C=$(probe "$K" "$BR")
if [ "$C" != 200 ]; then unset K; echo "Токен НЕ работает (HTTP ${C:-нет ответа}) — ничего не записано. Проверьте: доступ к esepx-site, Contents: Read-only, срок."; exit 1; fi
E=$(until_)
( umask 077; printf '%s\n' "$K" > "$F.new" ) && chmod 600 "$F.new" && mv -f "$F.new" "$F"; unset K
echo "Токен работает${E:+ (действует до $E)} и сохранён в $DIR/$F."
echo "Синхронизация…"
/usr/local/bin/esep-sync >> /var/log/esep-sync.log 2>&1 || echo "ВНИМАНИЕ: синхронизация завершилась с ошибкой — см. ниже"
rm -rf "$T"; main --check
}
main "$@" < /dev/null
