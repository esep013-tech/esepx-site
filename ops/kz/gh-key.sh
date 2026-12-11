#!/bin/bash
# Ключ доступа (deploy key, только чтение) сервера db.esepx.kz к закрытому репозиторию esepx-site (карточка docs/tasks/2026-12-11-repo-zakryt.md).
# Ключ создаётся на самом сервере; закрытая часть остаётся в /opt/esep-db/.gh-deploy (600) и никуда не уходит,
# на экран выводится только ОТКРЫТАЯ часть — её вставляют в GitHub → esepx-site → Settings → Deploy keys (без «Allow write access»).
# Запуск на сервере под root (консоль hoster.kz):
#   bash /opt/esep-db/ops/gh-key.sh           — создать ключ (если его нет) и показать открытую часть; повторный запуск ключ не меняет
#   bash /opt/esep-db/ops/gh-key.sh --check   — проверка: доступ по ключу, коммит сервера и GitHub, шаблоны писем, журнал синхронизации
#   bash /opt/esep-db/ops/gh-key.sh --new     — заменить ключ новым (старый в GitHub потом удалить)
# Открытая часть показывается и QR-кодом: если с экрана консоли не скопировать — навести камеру телефона, скопировать текст,
# вставить в GitHub с телефона (открытый ключ — не секрет).
# Синхронизация (esep-sync) при наличии ключа берёт код через git по ssh (зеркало /opt/esep-db/repo.git), без ключа — анонимно.
set -uo pipefail
main(){
DIR=/opt/esep-db; cd "$DIR" || { echo "Нет $DIR"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "Запустите под root"; exit 1; }
K=$DIR/.gh-deploy; CFG=$DIR/.gh-ssh-config
REPO=github-esep:esep013-tech/esepx-site.git
MAIL=https://esepx.kz/supabase/email
command -v git >/dev/null && command -v ssh-keygen >/dev/null || { apt-get update -qq; apt-get -y -qq install git openssh-client >/dev/null; }
# ключи сервера github.com — опубликованные GitHub (docs.github.com, «GitHub's SSH key fingerprints»; отпечатки SHA256:
# ED25519 +DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU, ECDSA p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM, RSA uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s);
# записаны заранее, подмена сервера не пройдёт (StrictHostKeyChecking yes). GitHub сменит ключи — обновить здесь и запустить скрипт снова.
cat > "$DIR/.gh-known_hosts" <<'KH'
github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=
KH
chmod 644 "$DIR/.gh-known_hosts"
# свой ssh-конфиг (не ~/.ssh/config: cron и консоль могут жить с разным HOME)
cat > "$CFG" <<CFG
Host github-esep
  HostName github.com
  User git
  IdentityFile $K
  IdentitiesOnly yes
  StrictHostKeyChecking yes
  UserKnownHostsFile $DIR/.gh-known_hosts
  ConnectTimeout 20
  BatchMode yes
CFG
chmod 600 "$CFG"
export GIT_SSH_COMMAND="ssh -F $CFG"

if [ "${1:-}" = --check ]; then
  BR=$(cat .sync-branch 2>/dev/null || echo main)
  G=""
  if [ -s "$K" ]; then
    if L=$(timeout 60 git ls-remote "$REPO" "refs/heads/$BR" 2>/dev/null) && [ -n "$L" ]; then
      G=$(printf '%s' "$L" | cut -c1-7); echo "доступ: по ключу — работает (отпечаток $(ssh-keygen -lf "$K.pub" | awk '{print $2}'))"
    else echo "доступ: по ключу — НЕ работает. Открытый ключ добавлен в GitHub → Deploy keys? Показать его: bash $DIR/ops/gh-key.sh"; fi
  else
    H=$(curl -sS -m 20 -o "$DIR/.gh-check" -w '%{http_code}' "https://api.github.com/repos/esep013-tech/esepx-site/commits/$BR" -H 'Accept: application/vnd.github.sha' 2>/dev/null)
    if [ "$H" = 200 ]; then G=$(tr -cd '0-9a-f' < "$DIR/.gh-check" | cut -c1-7); echo "доступ: без ключа (анонимно) — работает, пока репозиторий публичный"
    else echo "доступ: без ключа — НЕ работает (HTTP ${H:-нет ответа}). Создать ключ: bash $DIR/ops/gh-key.sh"; fi
    rm -f "$DIR/.gh-check"
  fi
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

if [ "${1:-}" = --new ] && [ -s "$K" ]; then mv -f "$K" "$K.old"; mv -f "$K.pub" "$K.pub.old" 2>/dev/null; echo "Прежний ключ отложен в $K.old — после проверки нового удалите его и в GitHub."; fi
if [ ! -s "$K" ]; then
  ( umask 077; ssh-keygen -q -t ed25519 -N '' -C "db.esepx.kz" -f "$K" ) || { echo "Ключ не создался"; exit 1; }
  echo "Ключ создан на сервере."
fi
chmod 600 "$K"; chmod 644 "$K.pub"
echo
echo "Откройте в браузере GitHub → репозиторий esepx-site → Settings → Deploy keys → Add deploy key:"
echo "  Title: db.esepx.kz;  Key: строка ниже целиком;  «Allow write access» НЕ отмечать;  Add key."
echo
cat "$K.pub"
echo
command -v qrencode >/dev/null || apt-get -y -qq install qrencode >/dev/null 2>&1 || true
if command -v qrencode >/dev/null; then echo "То же QR-кодом (камера телефона → скопировать текст → вставить в GitHub):"; qrencode -t UTF8 -m 2 < "$K.pub"; fi
echo "После добавления в GitHub проверка: bash $DIR/ops/gh-key.sh --check"
}
main "$@" < /dev/null
