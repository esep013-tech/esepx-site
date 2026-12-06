#!/bin/bash
# Хранилище паролей ЭЦП (Vaultwarden, совместим с приложениями Bitwarden) на сервере db.esepx.kz — рядом с базой кабинета.
# Адрес: https://vault.esepx.kz (DNS-запись A делает Жанна). Решение Жанны 06.12.2026, карточка docs/tasks/2026-12-06-hranilishche-ecp.md.
# Запуск на сервере под root (в VNC-консоли hoster.kz):
#   curl -fsSL https://raw.githubusercontent.com/esep013-tech/esepx-site/main/ops/kz/vault.sh | bash
# Новый токен админки (старый перестанет действовать):
#   curl -fsSL .../ops/kz/vault.sh | bash -s -- --new-admin-token
# Закрыть страницу /admin после настройки (открыть снова — --open-admin; выбор запоминается):
#   curl -fsSL .../ops/kz/vault.sh | bash -s -- --close-admin
#
# Что делает:
#  - контейнер vaultwarden/server (версия закреплена), данные — /opt/vault/data; наружу порт не открывается,
#    запросы идут только через Caddy базы кабинета (контейнер supabase-caddy) на vault.esepx.kz;
#  - своя docker-сеть esep-vault: в ней только vaultwarden и supabase-caddy (службы Supabase к хранилищу мимо Caddy не ходят,
#    хранилище не видит базу); caddy подключается к ней через /opt/esep-db/docker-compose.vault.yml — переживает пересоздание;
#  - регистрация закрыта (SIGNUPS_ALLOWED=false), вход новых — только по приглашению;
#  - токен админки генерируется здесь, на сервере, показывается один раз; на диске — только его argon2-хэш (/opt/vault/vault.env, 600);
#  - fail2ban: 5 неудачных входов (пароль, код 2FA, токен админки) за 15 мин — IP закрыт на 4 часа;
#  - ночная копия в 03:40 (после копии базы кабинета в 03:30): sqlite .backup + attachments + rsa_key* → /opt/vault-backup, 30 дней.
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
NEW_TOKEN=0; ADMIN_SET=""
for a in "$@"; do
  case "$a" in
    --new-admin-token) NEW_TOKEN=1;;
    --close-admin) ADMIN_SET=closed;;
    --open-admin) ADMIN_SET=open;;
    *) echo "Неизвестный ключ: $a"; exit 1;;
  esac
done

say(){ printf '\n\033[1;35m== %s\033[0m\n' "$*"; }
die(){ printf '\n\033[1;31mОШИБКА: %s\033[0m\n' "$*"; exit 1; }

[ "$(id -u)" = 0 ] || die "Запустите под root"
docker inspect supabase-caddy >/dev/null 2>&1 || die "Нет контейнера supabase-caddy — сначала база кабинета (ops/kz/install.sh)"
[ -f "$CADDY_DIR/Caddyfile" ] || die "Нет $CADDY_DIR/Caddyfile"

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

say "7/7 Ночная копия хранилища (03:40, хранится 30 дней)"
cat > /usr/local/bin/vault-backup <<'SH'
#!/bin/sh
# копия хранилища паролей ЭЦП (данные зашифрованы мастер-паролями пользователей); создан ops/kz/vault.sh
set -eu
umask 077
D=/opt/vault/data; B=/opt/vault-backup
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
sqlite3 "$D/db.sqlite3" ".backup '$T/db.sqlite3'"
[ "$(sqlite3 "$T/db.sqlite3" 'pragma integrity_check')" = ok ] || { echo "$(date -Is) копия базы хранилища повреждена"; exit 1; }
for x in "$D"/attachments "$D"/sends "$D"/config.json "$D"/rsa_key*; do [ -e "$x" ] && cp -a "$x" "$T/"; done
f="$B/vault-$(date +%F).tar.gz"
tar -czf "$f.part" -C "$T" . && mv -f "$f.part" "$f"
find "$B" -name 'vault-*.tar.gz' -mtime +30 -delete
echo "$(date -Is) копия $f готова"
SH
chmod 700 /usr/local/bin/vault-backup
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
