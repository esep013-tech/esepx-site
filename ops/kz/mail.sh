#!/bin/bash
# Письма входа на сервере db.esepx.kz: шаблоны писем с сайта esepx.kz (10.12.2026; с 11.12.2026 — не с GitHub).
#   bash /opt/esep-db/ops/mail.sh
# Служба входа (GoTrue) берёт шаблоны писем по ссылкам https://esepx.kz/supabase/email/*.html
# (раньше — raw.githubusercontent.com/…/main/supabase/email: прописал move.sh при переезде; после закрытия репозитория не откроются).
# Скрипт: сначала проверяет, что все 6 шаблонов отдаются с esepx.kz (если нет — стоп, ничего не меняет);
# затем копия docker-compose.esep.yml.bak-…, адреса GitHub -> esepx.kz, добавляет недостающее письмо «Код подтверждения»
# (reauthentication); перезапускает службу входа, чтобы она перечитала шаблоны.
# Пароли не спрашивает и не показывает. Повторный запуск ничего не ломает.
set -uo pipefail
main(){
cd /opt/esep-db || { echo "Нет /opt/esep-db"; exit 1; }
Y=docker-compose.esep.yml
OLD="https://raw.githubusercontent.com/esep013-tech/esepx-site/main/supabase/email"
E="https://esepx.kz/supabase/email"
if ! grep -q 'GOTRUE_MAILER_TEMPLATES_INVITE' "$Y"; then
  echo "Шаблоны писем на сервере НЕ прописаны — письма уходят стандартные английские."
  echo "Нужно настроить почту (пароль ящика info@esepx.kz) — напишите Claude, без пароля в чате."
  exit 1
fi
grep -q '^SMTP_HOST=' .env && echo "почта: $(grep '^SMTP_HOST=' .env | cut -d= -f2) / $(grep '^SMTP_USER=' .env | cut -d= -f2)" || echo "ВНИМАНИЕ: в .env нет SMTP_HOST"
# 1) шаблоны с нового адреса — все 6 (ответ 200 и в нём подстановка {{ . }} — это шаблон, а не страница сайта), иначе ничего не меняем
bad=""; for f in invite confirmation magic_link recovery email_change reauthentication; do
  curl -fsS -m 20 "$E/$f.html" 2>/dev/null | grep '{{ *\.' >/dev/null && echo "шаблон $f — доступен с esepx.kz" || bad="$bad $f"
done
if [ -n "$bad" ]; then echo "СТОП: с $E не отдаются:$bad — ничего не изменено (проверьте .htaccess на esepx.kz)."; exit 1; fi
# 2) копия и замена адресов
B=""; bak(){ [ -n "$B" ] || { B="$Y.bak-$(date +%F-%H%M%S)"; cp -p "$Y" "$B"; }; }
if grep -qF "$OLD" "$Y"; then
  bak; sed -i "s#$OLD#$E#g" "$Y"
  grep -qF "$OLD" "$Y" && echo "ВНИМАНИЕ: адреса GitHub остались" || echo "адреса шаблонов: GitHub -> esepx.kz"
fi
if ! grep -q 'GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION' "$Y"; then
  bak
  awk -v e="$E" '{ print } /GOTRUE_MAILER_SUBJECTS_EMAIL_CHANGE:/ { match($0, /^ */); s = substr($0, 1, RLENGTH);
    print s "GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION: " e "/reauthentication.html";
    print s "GOTRUE_MAILER_SUBJECTS_REAUTHENTICATION: \"Код подтверждения — ESEP\"" }' "$Y" > "$Y.tmp" && mv "$Y.tmp" "$Y"
  grep -q 'GOTRUE_MAILER_TEMPLATES_REAUTHENTICATION' "$Y" && echo "добавлено письмо «Код подтверждения»" || echo "ВНИМАНИЕ: не нашлась строка темы смены почты — письмо с кодом не добавлено"
fi
echo "--- прописано:"; grep -E 'GOTRUE_MAILER_(TEMPLATES|SUBJECTS)_' "$Y" | sed 's/^ *//'
[ -n "$B" ] && echo "копия прежних настроек: $B (откат: cp -p $B $Y && sh run.sh recreate auth)"
if sh run.sh recreate auth >/dev/null 2>&1; then echo "служба входа перезапущена — ГОТОВО"; else echo "ВНИМАНИЕ: служба входа не перезапустилась. Пришлите Claude вывод: cd /opt/esep-db && sh run.sh status"; exit 1; fi
}
main "$@" < /dev/null
