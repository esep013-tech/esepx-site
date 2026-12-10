#!/bin/bash
# Самопроверка ops/kz/vault-backup.sh без сервера (любой Linux с bash, openssl, python3):
#   bash ops/kz/vault-backup-test.sh
# docker (psql базы), curl (бакет) и sqlite3 подменяются заглушками в PATH; они пишут, что их просили, в журнал заглушек.
# Проверяет: HMAC = openssl dgst -hmac; верный ключ → «server ok» и загрузка в бакет; испорченный открытый ключ (строка kid верная,
# сам ключ битый) → строка error в backup_log и НИЧЕГО в бакет, файла .esepsrv нет; нет ключа → skip; сбой tar → error.
set -uo pipefail
S=$(cd "$(dirname "$0")" && pwd)/vault-backup.sh
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
ok(){ echo "OK   $*"; }
bad(){ echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$W/bin" "$W/data/attachments/x" "$W/bak"
python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('create table t(x)'); c.commit()" "$W/data/db.sqlite3"
head -c 3000 /dev/urandom > "$W/data/attachments/x/k.p12"; echo 'test' > "$W/data/rsa_key.pem"
cat > "$W/bin/sqlite3" <<'EOF'
#!/usr/bin/env python3
import sys, sqlite3, re
db, cmd = sys.argv[1], sys.argv[2]
m = re.match(r"\.backup '(.*)'", cmd)
if m:
    s = sqlite3.connect(db); d = sqlite3.connect(m.group(1)); s.backup(d); d.close()
else:
    print(sqlite3.connect(db).execute(cmd).fetchone()[0])
EOF
cat > "$W/bin/docker" <<'EOF'
#!/bin/bash
q=$(cat); echo "DB $* :: $q" >> "$MOCKLOG"
EOF
cat > "$W/bin/curl" <<'EOF'
#!/bin/bash
cat > /dev/null; o=''; m=''
while [ $# -gt 0 ]; do case "$1" in -o) o=$2; shift;; -X) m=$2; shift;; esac; shift; done
echo "HTTP $m" >> "$MOCKLOG"; printf '{}' > "$o"; printf 200
EOF
chmod +x "$W/bin/"*
printf 'SUPABASE_PUBLIC_URL=https://db.example\nSERVICE_ROLE_KEY=test-only\n' > "$W/env"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$W/priv.pem" 2>/dev/null
{ echo '# kid: test-selfcheck'; openssl pkey -in "$W/priv.pem" -pubout; } > "$W/pub.pem"
# испорченный: строка kid верная, начало DER-структуры ключа (первая строка base64) испорчено — openssl ключ не читает
{ echo '# kid: test-selfcheck'; openssl pkey -in "$W/priv.pem" -pubout | sed '2s/^.\{12\}/AAAAAAAAAAAA/'; } > "$W/badpub.pem"
openssl pkey -pubin -in "$W/badpub.pem" -noout 2>/dev/null && { echo "заготовка испорченного ключа читается — тест неверен"; exit 1; }

run(){ # run <открытый ключ> [папка копий] → код выхода; журнал заглушек — $W/mock.log
  : > "$W/mock.log"
  MOCKLOG="$W/mock.log" PATH="$W/bin:$PATH" VB_DATA="$W/data" VB_DIR="${2:-$W/bak}" VB_PUB="$1" VB_SBENV="$W/env" bash "$S" > "$W/out.log" 2>&1
}

# 1) HMAC
T=$W/h; mkdir -p "$T"
eval "$(sed -n '/^hmac(){/,/^}/p' "$S")"
openssl rand 32 > "$W/k"; head -c 50000 /dev/urandom > "$W/a"
mine=$(hmac "$W/k" "$W/a" | od -An -tx1 | tr -d ' \n')
ref=$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$(od -An -tx1 -v "$W/k" | tr -d ' \n')" -binary < "$W/a" | od -An -tx1 | tr -d ' \n')
if [ "$mine" = "$ref" ]; then ok "HMAC = openssl dgst -hmac"; else bad "HMAC не совпал"; fi

# 2) верный ключ
run "$W/pub.pem"; c=$?
if [ $c = 0 ] && grep -q "HTTP POST" "$W/mock.log" && grep -q -- "-v st=ok" "$W/mock.log"; then ok "верный ключ: загружено, server ok"
else bad "верный ключ"; cat "$W/out.log"; fi

# 3) испорченный открытый ключ
run "$W/badpub.pem"; c=$?
if [ $c != 0 ] && ! grep -q "HTTP POST" "$W/mock.log" && grep -q -- "-v st=error" "$W/mock.log" && ! grep -q -- "-v st=ok" "$W/mock.log"; then
  ok "испорченный ключ: в бакет ничего, в backup_log — error ($(grep -o 'ОШИБКА: .*' "$W/out.log" | head -1))"
else bad "испорченный ключ: код $c"; cat "$W/out.log" "$W/mock.log"; fi
# --seal с испорченным ключом: ошибка и файла нет
tgz=$(find "$W/bak" -name 'vault-*.tar.gz' | head -1)
if ! bash "$S" --seal "$tgz" "$W/x.esepsrv" "$W/badpub.pem" >/dev/null 2>&1 && [ ! -e "$W/x.esepsrv" ] && [ ! -e "$W/x.esepsrv.part" ]; then
  ok "--seal с испорченным ключом: ошибка, файла нет"
else bad "--seal с испорченным ключом"; fi

# 4) нет ключа → skip, в бакет ничего
run "$W/none.pem"; c=$?
if [ $c = 0 ] && ! grep -q "HTTP POST" "$W/mock.log" && grep -q -- "-v st=skip" "$W/mock.log"; then ok "нет ключа: skip"; else bad "нет ключа"; fi

# 5) сбой tar (папки копий нет) → error, в бакет ничего
run "$W/pub.pem" "$W/net-takoy-papki"; c=$?
if [ $c != 0 ] && ! grep -q "HTTP POST" "$W/mock.log" && grep -q -- "-v st=error" "$W/mock.log" && ! grep -q "готова" "$W/out.log"; then ok "сбой tar: error, «готова» не пишется"
else bad "сбой tar: код $c"; cat "$W/out.log"; fi

if [ $fails = 0 ]; then echo "Всё в порядке"; else echo "Ошибок: $fails"; exit 1; fi
