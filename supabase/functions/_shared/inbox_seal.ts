// Общий модуль: конверт для компьютера ESEP на сервере — тот же формат, что у браузера (cabinet/ecp.js, envelope) и Open-Envelope
// в ops/esep-pc/vault-inbox.ps1: случайный AES-256-GCM (IV 12 байт, тег 128 бит, AAD — строка вызывающего) + RSA-OAEP SHA-256 (ключ AES)
// открытым ключом компьютера ESEP. Результат {v:1, kid, ek, iv, ct} (base64). Расшифровать может только компьютер ESEP.
// Подключает _shared/onec_auth.ts (копия пароля «Робота» 1С в хранилище, карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md).
// Ключ — из _shared/inbox_key.ts (не с сайта); тест и бой — по адресу базы, как в onec-enroll. Открытый текст не пишется в логи.
import { INBOX_KEY_PROD, INBOX_KEY_TEST } from './inbox_key.ts';

export type InboxKey = { kid: string; fp: string; pub: CryptoKey };
export type InboxEnv = { v: 1; kid: string; ek: string; iv: string; ct: string };

const b64 = (u: Uint8Array) => { let s = ''; u.forEach((x) => (s += String.fromCharCode(x))); return btoa(s); };
const unb64 = (s: string) => { const t = atob(s), u = new Uint8Array(t.length); for (let i = 0; i < t.length; i++) u[i] = t.charCodeAt(i); return u; };
const hex = (u: Uint8Array) => [...u].map((x) => x.toString(16).padStart(2, '0')).join('');

export const inboxIsTest = () => /ovupvwfxkueisrdputys/.test(Deno.env.get('SUPABASE_URL') || '');

// {kid, spki, fp} → ключ; отпечаток SHA-256 от spki должен совпасть (опечатка или обрезанный ключ — не шифруем)
export async function inboxImport(k: { kid: string; spki: string; fp: string }): Promise<InboxKey> {
  if (!k || !k.kid || !k.spki) throw new Error('нет открытого ключа компьютера ESEP');
  const der = unb64(k.spki);
  const fp = hex(new Uint8Array(await crypto.subtle.digest('SHA-256', der)));
  if (String(k.fp || '').replace(/[^0-9a-f]/gi, '').toLowerCase() !== fp) throw new Error('открытый ключ компьютера ESEP повреждён (отпечаток не совпал)');
  const pub = await crypto.subtle.importKey('spki', der, { name: 'RSA-OAEP', hash: 'SHA-256' }, false, ['encrypt']);
  return { kid: String(k.kid), fp, pub };
}

let keyP: Promise<InboxKey> | null = null;
// ключ этого сервера (тест — тестовый компьютер ESEP); kid сверяет SQL (onec_vault_put: private.settings inbox_kids)
export function inboxKey(): Promise<InboxKey> {
  return keyP ??= inboxImport(inboxIsTest() ? INBOX_KEY_TEST : INBOX_KEY_PROD).catch((e) => { keyP = null; throw e; });
}

// конверт: obj → JSON → AES-GCM (AAD = aad) ; ключ AES → RSA-OAEP
export async function inboxSeal(key: InboxKey, aad: string, obj: unknown): Promise<InboxEnv> {
  const aes = await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, true, ['encrypt']);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const pt = new TextEncoder().encode(JSON.stringify(obj));
  try {
    const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: new TextEncoder().encode(aad), tagLength: 128 }, aes, pt));
    const raw = new Uint8Array(await crypto.subtle.exportKey('raw', aes));
    const ek = new Uint8Array(await crypto.subtle.encrypt({ name: 'RSA-OAEP' }, key.pub, raw));
    raw.fill(0);
    return { v: 1, kid: key.kid, ek: b64(ek), iv: b64(iv), ct: b64(ct) };
  } finally { pt.fill(0); }
}
