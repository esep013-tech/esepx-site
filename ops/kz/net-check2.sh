#!/bin/bash
# Проверка связи db.esepx.kz с 1С VCI, круг 2 (08.12.2026). Ничего не меняет; ставит только mtr-tiny, если его нет.
# vc04.vci.kz = 109.233.110.34, vc07.vci.kz = 185.146.0.131 — обе сети PS.kz. vc03.vci.kz не существует (NXDOMAIN).
echo "=== 1. Наш адрес ==="; ip -4 -br addr | grep -v '^lo' | grep -v '^docker\|^br-\|^veth'
echo "снаружи виден как: $(curl -s -m 10 https://api.ipify.org)"
echo "=== 2. Маршрут ==="; ip route get 109.233.110.34 | head -1; ip route get 185.146.0.131 | head -1
echo "=== 3. Наши запреты ==="
iptables -S OUTPUT | grep -E 'DROP|REJECT' || echo "OUTPUT: запретов нет"
iptables-save 2>/dev/null | grep -E '109\.233\.|185\.146\.' || echo "адресов VCI в правилах нет"
(fail2ban-client banned 2>/dev/null | grep -oE '(109\.233|185\.146)\.[0-9.]+') || echo "в fail2ban адресов VCI нет"
echo "=== 4. Соединение 443 (код, секунды; 000 = нет) ==="
for t in vc04.vci.kz vc07.vci.kz ps.kz hoster.kz google.com; do
  printf '%-12s ' "$t"; curl -s -o /dev/null -w "%{http_code} %{time_connect}\n" -m 10 "https://$t/"; done
printf '%-12s ' "vc04 :80"; curl -s -o /dev/null -w "%{http_code} %{time_connect}\n" -m 10 http://vc04.vci.kz/
echo "=== 5. Путь (TCP 443, 3 попытки) ==="
command -v mtr >/dev/null || apt-get install -y mtr-tiny >/dev/null 2>&1
for ip in 109.233.110.34 185.146.0.131 8.8.8.8; do echo "--- $ip"; mtr -T -P 443 -n -r -c 3 -m 8 "$ip" | tail -n +2; done
echo "=== Готово: снимок экрана — Claude ==="
