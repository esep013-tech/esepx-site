#!/bin/bash
# Ключ шифрования паролей «Робота» 1С (ONEC_KEY) на сервере db.esepx.kz — карточка docs/tasks/2026-12-09-parol-robota-1c.md, этап 1.
# Ключ создаётся на самом сервере и остаётся в /opt/esep-db/.env.functions (только root). Никуда его не пересылать и не печатать.
# Запуск на сервере под root (в VNC-консоли hoster.kz), только после «в бой» по этапу 1:
#   curl -fsSL https://raw.githubusercontent.com/esep013-tech/esepx-site/main/ops/kz/onec-key.sh | bash
# Повторный запуск ничего не меняет: если ключ уже есть, он остаётся (новый ключ сделал бы сохранённые пароли нечитаемыми).
# Резервная копия ключа — в Vaultwarden (запись «Служебное»), Жанна кладёт сама: на сервере
#   grep '^ONEC_KEY=' /opt/esep-db/.env.functions
# и скопировать значение в Vaultwarden, не в чат и не в файлы.
set -euo pipefail
DIR=/opt/esep-db; cd "$DIR" || { echo "Нет $DIR"; exit 1; }
F=.env.functions
touch "$F"; chmod 600 "$F"
if grep -q '^ONEC_KEY=.\+' "$F"; then
  echo "ONEC_KEY уже задан — оставляю как есть."
else
  K=$(openssl rand -base64 32)
  printf 'ONEC_KEY=%s\n' "$K" >> "$F"; unset K
  echo "ONEC_KEY создан на сервере."
fi
sh run.sh recreate functions >/dev/null 2>&1 && echo "Функции перезапущены." || echo "ВНИМАНИЕ: функции не перезапустились — cd $DIR && sh run.sh recreate functions"
echo "Не забудьте положить резервную копию ключа в Vaultwarden (запись «Служебное»)."
