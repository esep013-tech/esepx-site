#!/bin/bash
# Ночная копия хранилища паролей ЭЦП (Vaultwarden) на сервере db.esepx.kz. Ставит ops/kz/vault.sh в /usr/local/bin/vault-backup,
# cron 03:40 (после копии базы кабинета в 03:30), журнал /var/log/vault-backup.log.
#  1) копия на сервере — как раньше: sqlite .backup (+ integrity_check) + attachments + sends + config.json + rsa_key* →
#     /opt/vault-backup/vault-ГГГГ-ММ-ДД.tar.gz, 30 дней;
#  2) вторая копия — для компьютера ESEP (карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md, часть Б; ответы Жанны 10.12.2026):
#     архив шифруется открытым ключом компьютера ESEP (/opt/vault/backup-pub.pem, первая строка «# kid: …») и кладётся
#     в закрытый бакет esep-backup базы кабинета (vault/vault-ГГГГ-ММ-ДД.esepsrv), там — 3 последних. Компьютер ESEP забирает его
#     сам (ops/esep-pc/vault-backup.ps1, ссылка на чтение через robot-api), SSH не нужен. Строка о копии — private.backup_log
#     («Управление» → «Ошибки»). Нет ключа компьютера ESEP — копия на сервере делается, в бакет не идёт.
# Формат .esepsrv (читает ops/esep-pc/vault-common.ps1, Open-EsepServerBackup):
#   «ESEPSRV1» | длина kid (1 байт) | kid | длина ek (2 байта, старший первым) | ek | данные | HMAC-SHA256 (32 байта)
#   ek   = RSA-OAEP (SHA-256, MGF1 SHA-256) открытым ключом компьютера ESEP от S(32 байта) ‖ M(32 байта), случайных на каждую копию;
#   данные = openssl enc -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 с паролем hex(S): «Salted__» ‖ соль(8) ‖ шифротекст;
#   HMAC = HMAC-SHA256 ключом M по всему, что до него (шифровать, потом подпись) — проверяется до расшифровки.
# S, M и пароль — только в файлах $T (mktemp, 700, стираются trap) и не попадают в командную строку (не видны в списке процессов).
# Проверка на тесте без сервера: vault-backup.sh --seal <архив.tar.gz> <выход.esepsrv> <открытый ключ.pem> — только шифрование.
set -euo pipefail
umask 077
D=${VB_DATA:-/opt/vault/data}; B=${VB_DIR:-/opt/vault-backup}; PUB=${VB_PUB:-/opt/vault/backup-pub.pem}; SBENV=${VB_SBENV:-/opt/esep-db/.env}
BUCKET=esep-backup; KEEP_BUCKET=3; ITER=10000
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
log(){ echo "$(date -Is) $*"; }

# HMAC-SHA256: hmac <файл ключа, 32 байта> <файлы…> → 32 байта в stdout. Ключ не попадает в командную строку openssl:
# HMAC(K, m) = SHA256((K⊕opad) ‖ SHA256((K⊕ipad) ‖ m)) — RFC 2104, K дополнен нулями до 64 байт.
hmac(){
  local k i b ip='' op=''
  k=$(od -An -tx1 -v "$1" | tr -d ' \n'); shift
  [ ${#k} -eq 64 ] || { echo "ключ HMAC не 32 байта" >&2; return 1; }
  for ((i = 0; i < 64; i++)); do
    b=${k:$((i * 2)):2}; [ -n "$b" ] || b=00
    ip+=$(printf '\\x%02x' $((16#$b ^ 0x36))); op+=$(printf '\\x%02x' $((16#$b ^ 0x5c)))
  done
  # shellcheck disable=SC2059  # строка из \xHH — формат printf нужен намеренно (байты ключа без внешних программ)
  printf "$ip" > "$T/hi"
  # shellcheck disable=SC2059
  printf "$op" > "$T/ho"
  cat "$T/hi" "$@" | openssl dgst -sha256 -binary > "$T/hin" || return 1
  [ "$(stat -c %s "$T/hin")" -eq 32 ] || return 1
  cat "$T/ho" "$T/hin" | openssl dgst -sha256 -binary || return 1
  rm -f "$T/hi" "$T/ho" "$T/hin"
}
# shellcheck disable=SC2059
byte(){ printf "\\x$(printf %02x "$1")"; }

# kid открытого ключа: первая строка «# kid: <kid>»
pubkid(){ sed -n '1s/^# *kid: *\([A-Za-z0-9-]\{4,40\}\) *$/\1/p' "$1"; }

# seal <вход> <выход> <открытый ключ.pem> — зашифровать файл для компьютера ESEP
# seal вызывается как «seal … || fail» — там bash не выполняет set -e внутри функции, поэтому каждый шаг проверяется явно (|| return 1)
seal(){
  local in=$1 out=$2 pub=$3 kid ekn
  kid=$(pubkid "$pub"); [ -n "$kid" ] || { echo "в $pub нет первой строки «# kid: …»" >&2; return 1; }
  [ -s "$in" ] || { echo "нет архива $in" >&2; return 1; }
  rm -f "$out" "$out.part"
  openssl rand 32 > "$T/s" || return 1
  openssl rand 32 > "$T/m" || return 1
  { [ "$(stat -c %s "$T/s")" -eq 32 ] && [ "$(stat -c %s "$T/m")" -eq 32 ]; } || { echo "не получил случайные ключи" >&2; return 1; }
  od -An -tx1 -v "$T/s" | tr -d ' \n' > "$T/p" || return 1
  [ "$(stat -c %s "$T/p")" -eq 64 ] || { echo "пароль шифрования не собран" >&2; return 1; }
  cat "$T/s" "$T/m" > "$T/sm" || return 1
  openssl pkeyutl -encrypt -pubin -inkey "$pub" -in "$T/sm" -out "$T/ek" \
    -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 || { echo "открытый ключ компьютера ESEP не подошёл (pkeyutl)" >&2; return 1; }
  rm -f "$T/s" "$T/sm"
  [ -s "$T/ek" ] || { echo "ключ копии не зашифрован (ek пустой)" >&2; return 1; }
  ekn=$(stat -c %s "$T/ek") || return 1
  [ "$ekn" -ge 256 ] && [ "$ekn" -le 1024 ] || { echo "ключ копии неверной длины ($ekn)" >&2; return 1; }
  { printf 'ESEPSRV1'; byte ${#kid}; printf '%s' "$kid"; byte $((ekn >> 8)); byte $((ekn & 255)); cat "$T/ek"; } > "$T/hdr" || return 1
  openssl enc -aes-256-cbc -pbkdf2 -iter "$ITER" -md sha256 -salt -pass "file:$T/p" -in "$in" -out "$T/ct" || { echo "архив не зашифрован (openssl enc)" >&2; return 1; }
  rm -f "$T/p"
  [ -s "$T/ct" ] && [ "$(stat -c %s "$T/ct")" -gt "$(stat -c %s "$in")" ] || { echo "шифротекст пустой или короче архива" >&2; return 1; }
  hmac "$T/m" "$T/hdr" "$T/ct" > "$T/mac" || { echo "HMAC не посчитан" >&2; return 1; }
  rm -f "$T/m"
  [ "$(stat -c %s "$T/mac")" -eq 32 ] || { echo "HMAC не посчитан" >&2; return 1; }
  cat "$T/hdr" "$T/ct" "$T/mac" > "$out.part" || { rm -f "$out.part"; return 1; }
  mv -f "$out.part" "$out" || return 1
  rm -f "$T/hdr" "$T/ct" "$T/mac" "$T/ek"
}

if [ "${1:-}" = "--seal" ]; then
  [ $# -eq 4 ] || { echo "vault-backup.sh --seal <архив.tar.gz> <выход.esepsrv> <открытый ключ.pem>"; exit 1; }
  seal "$2" "$3" "$4"; echo "готово: $3 ($(stat -c %s "$3") байт, kid $(pubkid "$4"))"; exit 0
fi

# psql базы кабинета (локальный вход supabase_admin внутри контейнера, без пароля в командной строке)
db(){ docker exec -i supabase-db psql -U supabase_admin -d postgres -At -v ON_ERROR_STOP=1 "$@"; }
# строка в private.backup_log: dblog <имя> <размер> <sha256> <kid> <ok|error|skip> <текст ошибки>
dblog(){
  printf "select public.backup_server_put(:'n', nullif(:'s','')::bigint, :'h', :'k', :'st', :'e');\n" |
    db -v n="$1" -v s="$2" -v h="$3" -v k="$4" -v st="$5" -v e="$6" >/dev/null || log "не записал строку о копии в базу кабинета"
}
fail(){ log "ОШИБКА: $*"; dblog "" "" "" "" error "$*"; exit 1; }
# запрос к хранилищу файлов базы: ключ service role — из .env, в curl через stdin (-K -), не в командной строке
st(){
  local url key
  url=$(grep '^SUPABASE_PUBLIC_URL=' "$SBENV" | cut -d= -f2-); key=$(grep '^SERVICE_ROLE_KEY=' "$SBENV" | cut -d= -f2-)
  [ -n "$url" ] && [ -n "$key" ] || { echo "в $SBENV нет SUPABASE_PUBLIC_URL / SERVICE_ROLE_KEY" >&2; return 1; }
  local m=$1 path=$2; shift 2
  printf 'header = "apikey: %s"\nheader = "Authorization: Bearer %s"\n' "$key" "$key" |
    curl -sS -m 900 -K - -X "$m" -o "$T/resp" -w '%{http_code}' "$@" "$url/storage/v1/object/$BUCKET/$path"
}

# ---------- 1) копия на сервере (как раньше) ----------
mkdir -p "$T/v"
sqlite3 "$D/db.sqlite3" ".backup '$T/v/db.sqlite3'"
[ "$(sqlite3 "$T/v/db.sqlite3" 'pragma integrity_check')" = ok ] || fail "копия базы хранилища повреждена (integrity_check)"
for x in "$D"/attachments "$D"/sends "$D"/config.json "$D"/rsa_key*; do if [ -e "$x" ]; then cp -a "$x" "$T/v/"; fi; done
f="$B/vault-$(date +%F).tar.gz"
tar -czf "$f.part" -C "$T/v" . || { rm -f "$f.part"; fail "архив копии не собран (tar)"; }
mv -f "$f.part" "$f" || fail "архив копии не переименован"
rm -rf "$T/v"
find "$B" -name 'vault-*.tar.gz' -mtime +30 -delete
log "копия $f готова"

# ---------- 2) зашифрованная копия для компьютера ESEP ----------
name="vault-$(date +%F).esepsrv"
if [ ! -s "$PUB" ]; then
  log "нет открытого ключа компьютера ESEP ($PUB) — копия в бакет не отправлена"
  dblog "" "" "" "" skip "нет открытого ключа компьютера ESEP на сервере"; exit 0
fi
kid=$(pubkid "$PUB")
if ! seal "$f" "$T/$name" "$PUB" 2> "$T/seal.err"; then
  fail "не зашифровал копию для компьютера ESEP: $(grep -v '^$' "$T/seal.err" | tail -1 | cut -c1-300)"
fi
size=$(stat -c %s "$T/$name"); sha=$(sha256sum "$T/$name" | cut -d' ' -f1)
code=$(st POST "vault/$name" -H 'x-upsert: true' -H 'Content-Type: application/octet-stream' --data-binary "@$T/$name") || code=000
[ "$code" = 200 ] || fail "копия не загружена в бакет $BUCKET (HTTP $code: $(head -c 200 "$T/resp" 2>/dev/null | tr -d '\n'))"
rm -f "$T/$name"
dblog "$name" "$size" "$sha" "$kid" ok ""
log "копия $name ($size байт, kid $kid) — в бакете $BUCKET"
# в бакете — только 3 последних (компьютер ESEP хранит свои 30)
for n in $(printf "select public.backup_server_prune(%d);\n" "$KEEP_BUCKET" | db); do
  [[ $n =~ ^vault-[0-9]{4}-[0-9]{2}-[0-9]{2}\.esepsrv$ ]] || continue
  code=$(st DELETE "vault/$n") || code=000
  if [ "$code" = 200 ] || [ "$code" = 404 ] || [ "$code" = 400 ]; then
    printf "select public.backup_server_pruned(:'n');\n" | db -v n="$n" >/dev/null && log "из бакета убрана $n"
  else log "не убрал из бакета $n (HTTP $code)"; fi
done
