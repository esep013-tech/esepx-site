#!/bin/bash
# Хранилище паролей ЭЦП (Vaultwarden, совместим с приложениями Bitwarden) на сервере db.esepx.kz — рядом с базой кабинета.
# Адрес: https://vault.esepx.kz (DNS-запись A делает Жанна). Решение Жанны 06.12.2026, карточка docs/tasks/2026-12-06-hranilishche-ecp.md.
# Запуск на сервере под root (в VNC-консоли hoster.kz):
#   bash /opt/esep-db/ops/vault.sh
# (локальная копия из репозитория — её кладёт синхронизация esep-sync; с 11.12.2026 не curl … | bash с GitHub)
# Новый токен админки (старый перестанет действовать):
#   bash /opt/esep-db/ops/vault.sh --new-admin-token
# Закрыть страницу /admin после настройки (открыть снова — --open-admin; выбор запоминается):
#   bash /opt/esep-db/ops/vault.sh --close-admin
# Восстановить хранилище из копии (новый сервер после установки этим же скриптом; ops/kz/vault.md, «Восстановление на новом сервере»):
#   bash /opt/esep-db/ops/vault.sh --restore /root/vault-ГГГГ-ММ-ДД.tar.gz
#
# Что делает:
#  - контейнер vaultwarden/server (версия закреплена), данные — /opt/vault/data; наружу порт не открывается,
#    запросы идут только через Caddy базы кабинета (контейнер supabase-caddy) на vault.esepx.kz;
#  - своя docker-сеть esep-vault: в ней только vaultwarden и supabase-caddy (службы Supabase к хранилищу мимо Caddy не ходят,
#    хранилище не видит базу); caddy подключается к ней через /opt/esep-db/docker-compose.vault.yml — переживает пересоздание;
#  - регистрация закрыта (SIGNUPS_ALLOWED=false), вход новых — только по приглашению;
#  - токен админки генерируется здесь, на сервере, показывается один раз; на диске — только его argon2-хэш (/opt/vault/vault.env, 600);
#  - fail2ban: 5 неудачных входов (пароль, код 2FA, токен админки) за 15 мин — IP закрыт на 4 часа;
#  - ночная копия в 03:40 (после копии базы кабинета в 03:30): sqlite .backup + attachments + rsa_key* → /opt/vault-backup, 30 дней;
#    она же, зашифрованная открытым ключом компьютера ESEP (ops/kz/backup-pub.pem), — в закрытый бакет esep-backup базы кабинета,
#    откуда её каждую ночь забирает компьютер ESEP (ops/kz/vault-backup.sh, ops/esep-pc/vault-backup.ps1; 10.12.2026).
# Скрипт можно запускать повторно: сделанные шаги пропускаются, токен админки не меняется (без --new-admin-token).
# Записи хранилища зашифрованы на устройствах (мастер-паролем); сервер их не расшифровывает.
set -euo pipefail

DOMAIN="vault.esepx.kz"
IMAGE="vaultwarden/server:1.37.5"   # обновлять вместе с bw CLI на компьютере ESEP (ops/esep-pc/README.md)
DIR="/opt/vault"
BAK="/opt/vault-backup"
SB="/opt/esep-db"
CADDY_DIR="$SB/volumes/proxy/caddy"
VNET="esep-vault"
OPS="$SB/ops"   # локальные копии ops/kz/* (кладёт esep-sync)
NEW_TOKEN=0; ADMIN_SET=""; RESTORE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --new-admin-token) NEW_TOKEN=1;;
    --close-admin) ADMIN_SET=closed;;
    --open-admin) ADMIN_SET=open;;
    --restore) RESTORE=${2:-}; [ -n "$RESTORE" ] || { echo "--restore <архив vault-ГГГГ-ММ-ДД.tar.gz>"; exit 1; }; shift;;
    *) echo "Неизвестный ключ: $1"; exit 1;;
  esac
  shift
done

# файл из ops/kz: локальная копия, а если её нет (или задан VAULT_REF) — из зеркала repo.git или с GitHub (с токеном из .gh-token, если он есть; заголовок через stdin)
getf(){ local n=$1 out=$2 k u
  if [ -z "${VAULT_REF:-}" ] && [ -f "$OPS/$n" ]; then cp "$OPS/$n" "$out"; return; fi
  # зеркало репозитория, которое держит esep-sync при доступе по ключу (ops/kz/gh-key.sh)
  if [ -d "$SB/repo.git" ] && git -C "$SB/repo.git" show "refs/heads/${VAULT_REF:-main}:ops/kz/$n" > "$out" 2>/dev/null; then return; fi
  u="https://api.github.com/repos/esep013-tech/esepx-site/contents/ops/kz/$n?ref=${VAULT_REF:-main}"
  k=$(tr -cd 'A-Za-z0-9_' 2>/dev/null < "$SB/.gh-token" || true)
  if [ -n "$k" ]; then printf 'header = "Authorization: Bearer %s"\n' "$k" | curl -K - -fsSL -H 'Accept: application/vnd.github.raw' -o "$out" "$u"
  else curl -fsSL -H 'Accept: application/vnd.github.raw' -o "$out" "$u"; fi; }
say(){ printf '\n\033[1;35m== %s\033[0m\n' "$*"; }
die(){ printf '\n\033[1;31mОШИБКА: %s\033[0m\n' "$*"; exit 1; }

[ "$(id -u)" = 0 ] || die "Запустите под root"
docker inspect supabase-caddy >/dev/null 2>&1 || die "Нет контейнера supabase-caddy — сначала база кабинета (ops/kz/install.sh)"
[ -f "$CADDY_DIR/Caddyfile" ] || die "Нет $CADDY_DIR/Caddyfile"

# ---------- восстановление из копии (ops/kz/vault.md, «Восстановление на новом сервере») ----------
# Текущие данные не удаляются: переносятся в /opt/vault/data.before-restore-<время>. После — проверка базы и /alive.
if [ -n "$RESTORE" ]; then
  [ -f "$DIR/docker-compose.yml" ] || die "Хранилище ещё не установлено — сначала запустите скрипт без --restore"
  [ -f "$RESTORE" ] || die "Нет файла $RESTORE"
  command -v sqlite3 >/dev/null || { apt-get update -qq; apt-get -y -qq install sqlite3 >/dev/null; }
  say "Восстановление из $(basename "$RESTORE")"
  umask 077
  R=$(mktemp -d); trap 'rm -rf "$R"' EXIT
  tar -xzf "$RESTORE" -C "$R" || die "Архив не распаковался"
  [ -f "$R/db.sqlite3" ] || die "В архиве нет db.sqlite3 — это не копия хранилища"
  [ "$(sqlite3 "$R/db.sqlite3" 'pragma integrity_check')" = ok ] || die "База в архиве повреждена (integrity_check)"
  docker compose -f "$DIR/docker-compose.yml" stop
  STAMP=$(date +%Y%m%d-%H%M%S)
  [ -d "$DIR/data" ] && mv "$DIR/data" "$DIR/data.before-restore-$STAMP"
  mkdir -p "$DIR/data" && chmod 700 "$DIR/data"
  cp -a "$R/." "$DIR/data/"
  touch "$DIR/data/vaultwarden.log"
  docker compose -f "$DIR/docker-compose.yml" up -d
  for _ in $(seq 1 30); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' vaultwarden 2>/dev/null)" = healthy ] && break; sleep 3
  done
  [ "$(docker inspect -f '{{.State.Health.Status}}' vaultwarden)" = healthy ] || die "vaultwarden не поднялся после восстановления. Прежние данные — $DIR/data.before-restore-$STAMP. Пришлите Claude: docker logs --tail 50 vaultwarden"
  curl -fsS -m 15 "https://$DOMAIN/alive" >/dev/null 2>&1 && echo "ГОТОВО: https://$DOMAIN отвечает." || echo "Контейнер работает; https://$DOMAIN пока не отвечает — проверьте DNS (запись vault → IP этого сервера)."
  echo "Прежние данные (если были) — $DIR/data.before-restore-$STAMP. Удалите архив: rm -f $RESTORE (в нём ключ подписи сервера rsa_key)."
  exit 0
fi

say "1/7 Пакеты (sqlite3, argon2)"
export DEBIAN_FRONTEND=noninteractive
if ! command -v sqlite3 >/dev/null || ! command -v argon2 >/dev/null; then
  apt-get update -qq; apt-get -y -qq install sqlite3 argon2 >/dev/null
fi

say "2/7 Папки"
umask 077
mkdir -p "$DIR/data" "$BAK"
chmod 700 "$DIR" "$DIR/data" "$BAK"

say "3/7 Токен админки"
TOKEN=""
if [ ! -f "$DIR/vault.env" ] || [ "$NEW_TOKEN" = 1 ] || ! grep -q '^ADMIN_TOKEN=' "$DIR/vault.env"; then
  TOKEN=$(openssl rand -base64 48 | tr -d '\n/+=' | cut -c1-40)
  HASH=$(printf '%s' "$TOKEN" | argon2 "$(openssl rand -base64 32)" -e -id -k 65540 -t 3 -p 4)
  case "$HASH" in \$argon2id\$*) ;; *) die "argon2 не выдал хэш";; esac
  # одинарные кавычки — docker compose не трогает знаки $ внутри хэша
  printf "ADMIN_TOKEN='%s'\n" "$HASH" > "$DIR/vault.env.new"
  chmod 600 "$DIR/vault.env.new" && mv -f "$DIR/vault.env.new" "$DIR/vault.env"
  unset HASH
else
  echo "Токен уже задан — не меняю (новый: запуск с --new-admin-token)."
fi

say "4/7 Контейнер $IMAGE"
docker network inspect "$VNET" >/dev/null 2>&1 || docker network create "$VNET" >/dev/null
cat > "$DIR/docker-compose.yml" <<YML
# создан ops/kz/vault.sh — правки вносить в скрипт в репозитории
name: vault
services:
  vaultwarden:
    image: $IMAGE
    container_name: vaultwarden
    restart: unless-stopped
    env_file: ./vault.env
    environment:
      DOMAIN: "https://$DOMAIN"
      SIGNUPS_ALLOWED: "false"
      INVITATIONS_ALLOWED: "true"
      INVITATION_ORG_NAME: "ESEP"
      SHOW_PASSWORD_HINT: "false"
      PASSWORD_HINTS_ALLOWED: "false"
      SENDS_ALLOWED: "false"
      ORG_EVENTS_ENABLED: "true"
      EVENTS_DAYS_RETAIN: "365"
      ADMIN_SESSION_LIFETIME: "20"
      IP_HEADER: "X-Real-IP"
      LOG_FILE: "/data/vaultwarden.log"
      LOG_LEVEL: "warn"
      EXTENDED_LOGGING: "true"
      TZ: "Asia/Almaty"
    volumes:
      - ./data:/data
    mem_limit: 256m
    networks: [vault]
networks:
  vault:
    name: $VNET
    external: true
YML
chmod 600 "$DIR/docker-compose.yml"
docker compose -f "$DIR/docker-compose.yml" up -d
for _ in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' vaultwarden 2>/dev/null)" = healthy ] && break; sleep 3
done
[ "$(docker inspect -f '{{.State.Health.Status}}' vaultwarden)" = healthy ] || die "vaultwarden не поднялся. Пришлите Claude: docker logs --tail 50 vaultwarden"
# токен внутри контейнера должен быть хэшем, а не обрезанной строкой (значение не печатаем)
# shellcheck disable=SC2016
docker exec vaultwarden sh -c 'case "$ADMIN_TOKEN" in "\$argon2id\$v="*) exit 0;; *) exit 1;; esac' \
  || die "ADMIN_TOKEN в контейнере не похож на argon2-хэш — проверьте $DIR/vault.env"

say "5/7 Адрес $DOMAIN в Caddy"
# caddy — в сеть хранилища: сразу (без перезапуска) и в настройках compose базы (чтобы пережило пересоздание caddy)
cat > "$SB/docker-compose.vault.yml" <<YML
# создан ops/kz/vault.sh — Caddy видит хранилище в сети $VNET (там больше никого из Supabase)
services:
  caddy:
    networks: [default, vault]
networks:
  vault:
    name: $VNET
    external: true
YML
if ! grep -q 'docker-compose.vault.yml' "$SB/.env"; then
  cp -p "$SB/.env" "$SB/.env.before-vault-$(date +%Y%m%d-%H%M%S)"
  sed -i 's|^COMPOSE_FILE=\(.*\)$|COMPOSE_FILE=\1:docker-compose.vault.yml|' "$SB/.env"
fi
grep -q 'docker-compose.vault.yml' "$SB/.env" || echo "ВНИМАНИЕ: в $SB/.env нет COMPOSE_FILE — после пересоздания caddy подключить заново: docker network connect $VNET supabase-caddy"
( cd "$SB" && docker compose config -q ) || {
  sed -i 's|:docker-compose.vault.yml||' "$SB/.env"
  die "Настройки compose базы не сошлись — убрал docker-compose.vault.yml из COMPOSE_FILE, кабинет не тронут. Пришлите Claude вывод выше."
}
docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' supabase-caddy | grep -qw "$VNET" \
  || docker network connect "$VNET" supabase-caddy

# новый выбор --close-admin/--open-admin запоминается только после успешного reload Caddy
ADMIN_STATE=${ADMIN_SET:-$(cat "$DIR/admin-state" 2>/dev/null || echo open)}
ADMIN_BLOCK=""
[ "$ADMIN_STATE" = closed ] && ADMIN_BLOCK=$'    # страница админки закрыта (vault.sh --close-admin); открыть — vault.sh --open-admin\n    respond /admin* 404\n'
STAMP=$(date +%Y%m%d-%H%M%S)
# копия перед правкой — в каждом запуске; при ошибке возвращаем именно её (чужие правки не откатываются)
cp -p "$CADDY_DIR/Caddyfile" "$CADDY_DIR/Caddyfile.bak-$STAMP"
HAD_VC=0; [ -f "$CADDY_DIR/vault.caddy" ] && { cp -p "$CADDY_DIR/vault.caddy" "$CADDY_DIR/vault.caddy.bak-$STAMP"; HAD_VC=1; }
cat > "$CADDY_DIR/vault.caddy" <<CADDY
# создан ops/kz/vault.sh — хранилище паролей ЭЦП
$DOMAIN {
    encode zstd gzip
    header {
        Strict-Transport-Security "max-age=31536000;"
        X-Content-Type-Options nosniff
        Referrer-Policy same-origin
        X-Robots-Tag "noindex, nofollow"
        -Server
    }
${ADMIN_BLOCK}    reverse_proxy vaultwarden:80 {
        header_up X-Real-IP {remote_host}
    }
}
CADDY
grep -q 'import /etc/caddy/vault.caddy' "$CADDY_DIR/Caddyfile" || printf '\nimport /etc/caddy/vault.caddy\n' >> "$CADDY_DIR/Caddyfile"
if ! docker exec supabase-caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile; then
  cp -p "$CADDY_DIR/Caddyfile.bak-$STAMP" "$CADDY_DIR/Caddyfile"
  if [ "$HAD_VC" = 1 ]; then cp -p "$CADDY_DIR/vault.caddy.bak-$STAMP" "$CADDY_DIR/vault.caddy"; else rm -f "$CADDY_DIR/vault.caddy"; fi
  docker exec supabase-caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile || true
  die "Caddy не принял настройку — вернул копию $STAMP, кабинет работает как раньше. Пришлите Claude вывод выше."
fi
[ -n "$ADMIN_SET" ] && echo "$ADMIN_SET" > "$DIR/admin-state"
echo "Страница /admin: $([ "$ADMIN_STATE" = closed ] && echo закрыта || echo 'открыта (после настройки: --close-admin)')"
# старые копии Caddyfile и vault.caddy — храним 30 дней
find "$CADDY_DIR" -maxdepth 1 \( -name 'Caddyfile.bak-*' -o -name 'vault.caddy.bak-*' \) -mtime +30 -delete || true

say "6/7 Защита от подбора (fail2ban) и журнал"
cat > /etc/fail2ban/filter.d/vaultwarden.conf <<'F2B'
[Definition]
failregex = ^.*Username or password is incorrect\. Try again\. IP: <ADDR>\. Username:.*$
            ^.*Invalid admin token\. IP: <ADDR>.*$
            ^.*Invalid TOTP code! Server time: .* IP: <ADDR>$
ignoreregex =
F2B
# трафик к контейнерам идёт мимо INPUT — закрываем в цепочке DOCKER-USER; protocol=all — и TCP, и UDP (HTTP/3 на 443/udp)
cat > /etc/fail2ban/jail.d/vaultwarden.local <<F2B
[vaultwarden]
enabled = true
filter = vaultwarden
logpath = $DIR/data/vaultwarden.log
banaction = iptables-allports[chain="DOCKER-USER", protocol="all"]
maxretry = 5
findtime = 15m
bantime = 4h
F2B
touch "$DIR/data/vaultwarden.log"
systemctl restart fail2ban || echo "fail2ban не перезапустился — проверить: systemctl status fail2ban"
cat > /etc/logrotate.d/vaultwarden <<LR
$DIR/data/vaultwarden.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
LR

say "7/7 Ночная копия хранилища (03:40, хранится 30 дней; зашифрованная — для компьютера ESEP)"
# скрипт копии — из репозитория (ops/kz/vault-backup.sh, локальная копия в /opt/esep-db/ops), проверяется на синтаксис до замены
getf vault-backup.sh /usr/local/bin/vault-backup.new || die "Нет vault-backup.sh (ни в $OPS, ни на GitHub)"
bash -n /usr/local/bin/vault-backup.new || die "vault-backup.sh не прошёл проверку синтаксиса — прежний оставлен"
chmod 700 /usr/local/bin/vault-backup.new && mv -f /usr/local/bin/vault-backup.new /usr/local/bin/vault-backup
# открытый ключ компьютера ESEP (не секрет) — ops/kz/backup-pub.pem; пока его нет — копия только на сервере
if getf backup-pub.pem "$DIR/backup-pub.pem.new" 2>/dev/null \
   && head -1 "$DIR/backup-pub.pem.new" | grep -Eq '^# *kid: *[A-Za-z0-9-]{4,40} *$' \
   && openssl pkey -pubin -in "$DIR/backup-pub.pem.new" -noout 2>/dev/null; then
  chmod 600 "$DIR/backup-pub.pem.new" && mv -f "$DIR/backup-pub.pem.new" "$DIR/backup-pub.pem"
  echo "Ключ компьютера ESEP для копий: $(head -1 "$DIR/backup-pub.pem" | sed 's/^# *//'), отпечаток $(openssl pkey -pubin -in "$DIR/backup-pub.pem" -outform DER 2>/dev/null | sha256sum | cut -c1-16)…"
else
  rm -f "$DIR/backup-pub.pem.new"
  [ -s "$DIR/backup-pub.pem" ] && echo "Ключ компьютера ESEP в репозитории не найден — оставлен прежний." \
    || echo "Ключа компьютера ESEP для копий ещё нет (ops/esep-pc/README.md, шаг 11) — копия только на сервере."
fi
echo '40 3 * * * root /usr/local/bin/vault-backup >> /var/log/vault-backup.log 2>&1' > /etc/cron.d/vault-backup
/usr/local/bin/vault-backup || echo "Пробная копия не удалась — пришлите Claude: tail /var/log/vault-backup.log"

echo
IP=$(curl -fsS -m 10 https://api.ipify.org || true)
DNS=$(getent hosts "$DOMAIN" | awk '{print $1}' | head -1 || true)
echo "IP сервера: ${IP:-?}; $DOMAIN указывает на: ${DNS:-ещё не указывает}"
if curl -fsS -m 15 "https://$DOMAIN/alive" >/dev/null 2>&1; then
  echo "ГОТОВО: https://$DOMAIN отвечает по HTTPS."
else
  echo "Хранилище запущено. HTTPS заработает сам, когда $DOMAIN будет указывать на ${IP:-IP сервера} (до 1 часа после записи DNS)."
fi
echo "Память сервера:"; free -m | sed -n '1,3p'
if [ -n "$TOKEN" ]; then
  printf '\n\033[1;33m================ ТОКЕН АДМИНКИ — ПОКАЗЫВАЕТСЯ ОДИН РАЗ ================\033[0m\n'
  printf '  %s\n' "$TOKEN"
  printf '\033[1;33m  Вход: https://%s/admin\n  Запишите на бумагу рядом с мастер-паролем. На сервере его нет — только хэш.\n  Потеряли — запустите скрипт с --new-admin-token.\033[0m\n' "$DOMAIN"
  printf '\033[1;33m=======================================================================\033[0m\n'
  unset TOKEN
fi
