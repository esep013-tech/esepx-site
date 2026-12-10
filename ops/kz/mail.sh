#!/bin/bash
# Письма входа на сервере db.esepx.kz: проверка и дополнение шаблонов (10.12.2026).
#   curl -fsSL https://raw.githubusercontent.com/esep013-tech/esepx-site/main/ops/kz/mail.sh | bash
# Служба входа (GoTrue) берёт шаблоны писем по ссылкам на supabase/email/*.html ветки main
# (их прописал move.sh при переезде, если тогда ввели пароль почты info@esepx.kz).
# Скрипт: показывает, что прописано; добавляет недостающее письмо «Код подтверждения»
# (reauthentication); перезапускает службу входа, чтобы она перечитала шаблоны.
# Пароли не спрашивает и не показывает. Повторный запуск ничего не ломает.
set -uo pipefail
main(){
cd /opt/esep-db || { echo "Нет /opt/esep-db"; exit 1; }
Y=docker-compose.esep.yml
E="https://raw.githubusercontent.com/esep013-tech/esepx-site/main/supabase/email"
if ! grep -q 'GOTRUE_MAILER_TEMPLATES_INVITE' "$Y"; then
  echo "Шаблоны писем на сервере НЕ прописаны — письма уходят стандартные английские."
  echo "Нужно настроить почту (пароль ящика info@esepx.kz) — напишите Claude, без пароля в чате."
  exit 1
fi
grep -q '^SMTP_HOST=' .env && echo "почта: $(grep '^SMTP_HOST=' .env | cut -d= -f2) / $(grep '^SMTP_USER=' .env | cut -d= -f2)" || echo "ВНИМАНИЕ: в .env нет SMTP_HOST"
if ! grep -q 'GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION' "$Y"; then
  cp -p "$Y" "$Y.bak-$(date +%F-%H%M)"
  awk -v e="$E" '{ print } /GOTRUE_MAILER_SUBJECTS_EMAIL_CHANGE:/ { match($0, /^ */); s = substr($0, 1, RLENGTH);
    print s "GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION: " e "/reauthentication.html";
    print s "GOTRUE_MAILER_SUBJECTS_REAUTHENTICATION: \"Код подтверждения — ESEP\"" }' "$Y" > "$Y.tmp" && mv "$Y.tmp" "$Y"
  grep -q 'GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION' "$Y" && echo "добавлено письмо «Код подтверждения»" || echo "ВНИМАНИЕ: не нашлась строка темы смены почты — письмо с кодом не добавлено"
fi
echo "--- прописано:"; grep -E 'GOTRUE_MAILER_(TEMPLATES|SUBJECTS)_' "$Y" | sed 's/^ *//'
for f in invite confirmation magic_link recovery email_change reauthentication; do
  curl -fsS -m 20 -o /dev/null "$E/$f.html" && echo "шаблон $f — доступен" || echo "ВНИМАНИЕ: шаблон $f не скачивается с GitHub"
done
if sh run.sh recreate auth >/dev/null 2>&1; then echo "служба входа перезапущена — ГОТОВО"; else echo "ВНИМАНИЕ: служба входа не перезапустилась. Пришлите Claude вывод: cd /opt/esep-db && sh run.sh status"; exit 1; fi
}
main "$@" < /dev/null
