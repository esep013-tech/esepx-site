#!/bin/bash
# Проверка связи сервера db.esepx.kz с 1С VCI (vc04/vc03). Ничего не меняет, кроме установки traceroute.
echo "=== Адрес vc04 ==="; getent hosts vc04.vci.kz
echo "=== Ответ 1С (код, секунды; 000 = нет ответа) ==="
for h in vc04 vc03; do curl -sS -o /dev/null -w "$h: %{http_code} %{time_total}\n" --max-time 20 https://$h.vci.kz/ 2>&1 | tail -1; done
echo "=== Путь до 109.233.110.34:443 ==="
command -v traceroute >/dev/null || apt-get install -y traceroute >/dev/null 2>&1
traceroute -T -p 443 -n -m 20 -w 2 109.233.110.34
echo "=== Готово: снимок экрана — Claude ==="
