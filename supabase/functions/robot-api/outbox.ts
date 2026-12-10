// Выдача утерянных ключей и паролей владельцу фирмы — «обратный почтовый ящик» (карточка docs/tasks/2026-12-10-uteryannye-klyuchi.md):
// компьютер ESEP (ops/esep-pc/vault-outbox.ps1) забирает подтверждённые администратором заявки, шифрует секрет под открытый ключ браузера
// владельца и отдаёт шифротекст. Сервер секретов не видит — здесь только проверка ответа компьютера (вид конверта, несекретные сведения, коды).

// конверт для браузера: {v:1, ek, iv, ct} — ek: RSA-OAEP 4096 (684 знака base64), iv: 12 байт, ct: AES-GCM с тегом; не больше 700 000 знаков
const B64 = /^[A-Za-z0-9+/]+={0,2}$/;
export function outEnv(e: unknown): { v: string; ek: string; iv: string; ct: string } | null {
  if (!e || typeof e !== 'object' || Array.isArray(e)) return null;
  const o = e as Record<string, unknown>;
  if (String(o.v ?? '') !== '1') return null;
  const ek = String(o.ek ?? ''), iv = String(o.iv ?? ''), ct = String(o.ct ?? '');
  if (ek.length < 600 || ek.length > 1100 || !B64.test(ek)) return null;
  if (iv.length !== 16 || !B64.test(iv)) return null;
  if (ct.length < 24 || !B64.test(ct)) return null;
  if (ek.length + iv.length + ct.length > 690000) return null;
  // лишние поля (вдруг пароль открытым текстом) не пропускаем
  return { v: '1', ek, iv, ct };
}

// несекретное о выданном: сколько файлов, имена файлов ключа, «прежний ключ» (кабинетом не проверен)
export function outMeta(m: unknown): { files?: number; names?: string[]; legacy?: boolean } {
  const out: { files?: number; names?: string[]; legacy?: boolean } = {};
  if (!m || typeof m !== 'object' || Array.isArray(m)) return out;
  const o = m as Record<string, unknown>;
  const n = Number(o.files);
  if (Number.isFinite(n) && n >= 0) out.files = Math.min(50, Math.floor(n));
  if (Array.isArray(o.names)) {
    const names = o.names.map((x) => (String(x ?? '').split(/[\\/]/).pop() || '').replace(/\s+/g, ' ').trim().slice(0, 120))
      .filter((x) => /\.(p12|pfx)$/i.test(x)).slice(0, 20);
    if (names.length) out.names = names;
  }
  if (typeof o.legacy === 'boolean') out.legacy = o.legacy;
  return out;
}

// коды отказа компьютера ESEP: окончательные (заявка закрыта, владельцу — текст) и временные (заявка снова ждёт)
export const OUT_FINAL = ['not_found_vault', 'no_file', 'bad_pubkey', 'refused', 'too_big'];
export function outCode(c: unknown): string {
  const s = String(c ?? '').trim().toLowerCase().replace(/[^a-z_]/g, '').slice(0, 40);
  return s || 'temp';
}
