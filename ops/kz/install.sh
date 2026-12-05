#!/bin/bash
# Установка базы кабинета ESEP (Supabase) на сервер в Казахстане — db.esepx.kz.
# Запуск на чистом сервере Ubuntu 24.04 под root:
#   curl -fsSL <адрес этого файла> | bash
# Пароли и ключи генерируются на самом сервере и остаются в /opt/esep-db/.env (только root).
# Скрипт можно запускать повторно: уже сделанные шаги пропускаются.
set -euo pipefail

DOMAIN="db.esepx.kz"
DIR="/opt/esep-db"
SB_REF="self-hosted/v0.8.6"

say(){ printf '\n\033[1;35m== %s\033[0m\n' "$*"; }

[ "$(id -u)" = 0 ] || { echo "Запустите под root"; exit 1; }

say "1/6 Обновление системы и защита"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get -y -qq upgrade
apt-get -y -qq install curl git jq openssl ufw unattended-upgrades fail2ban ca-certificates >/dev/null
timedatectl set-timezone Asia/Almaty || true
# файл подкачки 2 ГБ — запас памяти для 4 ГБ сервера
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
ufw allow 22/tcp >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; ufw allow 443/udp >/dev/null
ufw --force enable >/dev/null
systemctl enable --now fail2ban >/dev/null 2>&1 || true

say "2/6 Docker и Supabase ($SB_REF)"
if [ ! -f "$DIR/docker-compose.yml" ]; then
  cd /opt
  curl -fsSL "https://raw.githubusercontent.com/supabase/supabase/$SB_REF/docker/setup.sh" -o /tmp/sb-setup.sh
  sh /tmp/sb-setup.sh -y --ref "$SB_REF" --project-dir esep-db
fi
cd "$DIR"

say "3/6 Настройка адресов"
setenv(){ # setenv KEY VALUE — заменить или добавить строку в .env
  if grep -q "^$1=" .env; then sed -i "s|^$1=.*$|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}
setenv SUPABASE_PUBLIC_URL "https://$DOMAIN"
setenv API_EXTERNAL_URL "https://$DOMAIN/auth/v1"
setenv SITE_URL "https://esepx.kz/cabinet/"
setenv ADDITIONAL_REDIRECT_URLS "https://esepx.kz/cabinet/**,https://test.esepx.kz/cabinet/**"
setenv PROXY_DOMAIN "$DOMAIN"
setenv ENABLE_PHONE_SIGNUP "false"
setenv ENABLE_ANONYMOUS_USERS "false"
setenv FUNCTIONS_MEMORY_LIMIT "512m"
chmod 600 .env

# База и пул соединений — только изнутри сервера, наружу не открываем
cat > docker-compose.esep.yml <<'YML'
services:
  supavisor:
    ports: !override
      - "127.0.0.1:${POSTGRES_PORT}:5432"
      - "127.0.0.1:${POOLER_PROXY_PORT_TRANSACTION}:6543"
YML
sh run.sh config add caddy >/dev/null
grep -q 'docker-compose.esep.yml' .env || sed -i 's|^COMPOSE_FILE=\(.*\)$|COMPOSE_FILE=\1:docker-compose.esep.yml|' .env

say "4/6 Ночная резервная копия базы (03:30, хранится 14 дней)"
mkdir -p /opt/esep-backup && chmod 700 /opt/esep-backup
cat > /usr/local/bin/esep-backup <<'SH'
#!/bin/sh
set -e
f=/opt/esep-backup/esep-$(date +%F).sql.gz
docker exec supabase-db pg_dumpall -U supabase_admin | gzip > "$f.part" && mv "$f.part" "$f"
find /opt/esep-backup -name 'esep-*.sql.gz' -mtime +14 -delete
SH
chmod 700 /usr/local/bin/esep-backup
echo '30 3 * * * root /usr/local/bin/esep-backup' > /etc/cron.d/esep-backup

say "5/6 Запуск (первый раз — несколько минут)"
sh run.sh start || { echo "Не все службы поднялись. Пришлите Claude вывод: cd $DIR && sh run.sh status"; exit 1; }

say "6/6 Проверка"
sh run.sh status | sed -n '1,40p'
IP=$(curl -fsS https://api.ipify.org || true)
DNS=$(getent hosts "$DOMAIN" | awk '{print $1}' | head -1 || true)
echo
echo "IP сервера: $IP; $DOMAIN указывает на: ${DNS:-ещё не указывает}"
if curl -fsS -m 10 "https://$DOMAIN/auth/v1/health" -H "apikey: $(grep '^ANON_KEY=' .env | cut -d= -f2-)" >/dev/null 2>&1; then
  echo "ГОТОВО: https://$DOMAIN отвечает по HTTPS."
else
  echo "Службы запущены. HTTPS заработает сам, когда $DOMAIN будет указывать на $IP."
fi
echo "Пароли и ключи — только в $DIR/.env на этом сервере. Никому их не пересылайте."
