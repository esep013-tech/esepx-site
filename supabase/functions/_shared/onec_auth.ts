// Общий модуль: логин и пароль «Робота» для облачной 1С и сам запрос в OData — одна функция для всех (решение Жанны 01.12.2026).
// Подключают onec-check, onec-need, robot-1c, inv-1c, akt-1c, bank-1c, bank-write, bill-1c и _shared/onec_write.ts.
//
// Пароль «Робота» — свой у каждой базы 1С (решение Жанны 09.12.2026, карточка docs/tasks/2026-12-09-parol-robota-1c.md):
//   private.onec_cred — шифротекст AES-256-GCM, ключ ONEC_KEY только в окружении функций (в базе его нет);
//   AAD = адрес базы + логин: запись, перенесённая к другому адресу, не расшифровывается.
//   Копия рабочего пароля — в хранилище ESEP на компьютере ESEP (onecVaultCopy, решение Жанны 10.12.2026); клиентам не выдаётся.
// Нет пароля базы — пока идёт переход, общий логин ONEC_USER / ONEC_PASSWORD (выключается private.settings onec_common_off = 'true').
// Правила: только https; переадресация = ошибка (по ней не идём и пароль не шлём); пароль уходит только на адрес своей базы.
// Пароль и заголовок Authorization не пишутся в логи, ответы и ошибки.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { inboxKey, inboxSeal } from './inbox_seal.ts';

const USER = Deno.env.get('ONEC_USER') || '';
const PASS = Deno.env.get('ONEC_PASSWORD') || '';
const KEY = Deno.env.get('ONEC_KEY') || '';   // base64, 32 байта
export const NO_COMMON = 'Логин и пароль 1С не заданы в секретах кабинета';

export class OnecError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; this.name = 'OnecError'; }
}

// Адрес базы: https, хост в нижнем регистре без :443, путь как есть, без «#…» и «/» на конце. Повторяет private.onec_base в SQL.
// Однозначный вид (проверка кода 09.12.2026): хост — только латиница, цифры, «.» и «-», с точкой, последняя часть начинается с буквы
// (никаких IP, [::1], «kong», «\», «%», юникода и xn--, точки на конце); порт 1–65535 без ведущих нулей; в пути нет «\», «//», «/./», «/../»,
// кривых %-последовательностей и %00 %23 %25 %2e %2f %3f %5c. Пробелы и невидимые символы в любом месте — отказ (круг 2 проверки).
const BAD_URL = 'Адрес 1С записан неверно — проверьте адрес 1С';
const asciiLower = (x: string) => x.replace(/[A-Z]/g, (c) => c.toLowerCase());
// пробельные, управляющие и невидимые символы — отказ (не обрезаем: SQL и TS должны видеть одно и то же); тот же класс в SQL
const BAD_CH = /[\x00-\x20\x7f\u0085\u00a0\u1680\u2000-\u200f\u2028\u2029\u202f\u205f\u3000\ufeff]/;
export function onecBase(url: string): string {
  const raw = String(url || '');
  if (BAD_CH.test(raw)) throw new OnecError('bad_url', BAD_URL);
  const s = raw.replace(/#.*$/, '').replace(/\/+$/, '');
  if (!/^https:\/\//i.test(s)) throw new OnecError('not_https', 'Адрес 1С должен начинаться с https://');
  const m = s.match(/^https:\/\/([^/?#]+)(\/[^?#]*)?$/i);
  if (!m) throw new OnecError('bad_url', BAD_URL);
  const hp = asciiLower(m[1]).match(/^([a-z0-9.-]+)(?::([0-9]{1,5}))?$/);
  if (!hp) throw new OnecError('bad_url', BAD_URL);
  const name = hp[1], port = hp[2];
  if (!/^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]([a-z0-9-]*[a-z0-9])?$/.test(name) || /(^|\.)xn--/.test(name)) throw new OnecError('bad_url', BAD_URL);
  if (port !== undefined && (!/^[1-9][0-9]*$/.test(port) || Number(port) > 65535)) throw new OnecError('bad_url', BAD_URL);
  const path = (m[2] || '').replace(/\/+$/, '');
  // путь: без «\», «//», сегментов «.» и «..»; «%» — только как %XX, и не %00 %23 %25 %2e %2f %3f %5c
  if (/\\|\/\//.test(path) || /(^|\/)\.\.?(\/|$)/.test(path) || /%/.test(path.replace(/%[0-9a-f]{2}/gi, '')) || /%(00|23|25|2e|2f|3f|5c)/i.test(path)) throw new OnecError('bad_url', BAD_URL);
  const host = port && port !== '443' ? name + ':' + port : name, base = 'https://' + host + path;
  // контроль: так же адрес поймёт и fetch (кириллица в пути у URL закодирована — сравниваем раскодированное)
  let u: URL;
  try { u = new URL(base); } catch { throw new OnecError('bad_url', BAD_URL); }
  let up = '', pp = '';
  try { up = decodeURI(u.pathname); pp = decodeURI(path || '/'); } catch { throw new OnecError('bad_url', BAD_URL); }
  if (u.origin !== 'https://' + host || u.username || u.password || u.search || up !== pp) throw new OnecError('bad_url', BAD_URL);
  return base;
}
// логин «Робота»: не пустой, без «:» (ломает Basic) и переводов строки
export function onecLoginOk(login: string) { return !!login && !/[:\r\n]/.test(login); }

let srv: ReturnType<typeof createClient> | null = null;
const db = () => srv ??= createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });

function basic(u: string, p: string) {
  const b = new TextEncoder().encode(u + ':' + p); let s = ''; b.forEach((x) => (s += String.fromCharCode(x)));   // 1С понимает логин кириллицей в UTF-8
  return 'Basic ' + btoa(s);
}
const b64 = (u: Uint8Array) => { let s = ''; u.forEach((x) => (s += String.fromCharCode(x))); return btoa(s); };
const unb64 = (s: string) => { const t = atob(s), u = new Uint8Array(t.length); for (let i = 0; i < t.length; i++) u[i] = t.charCodeAt(i); return u; };
const aad = (base: string, login: string) => new TextEncoder().encode('onec|' + base + '|' + login);

let keyP: Promise<{ key: CryptoKey; kid: string }> | null = null;
function key() {
  if (!KEY) throw new OnecError('no_key', 'На сервере не задан ключ ONEC_KEY — пароли «Робота» 1С не расшифровать');
  return keyP ??= (async () => {
    let raw = new Uint8Array(0);
    try { raw = unb64(KEY.trim()); } catch { /* не base64 */ }
    if (raw.length !== 32) throw new OnecError('no_key', 'Ключ ONEC_KEY на сервере неверный: нужно 32 байта в base64');
    const h = new Uint8Array(await crypto.subtle.digest('SHA-256', raw));
    const kid = [...h.slice(0, 4)].map((x) => x.toString(16).padStart(2, '0')).join('');
    return { key: await crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt', 'decrypt']), kid };
  })();
}

// Шифрование пароля базы: AES-256-GCM, AAD — адрес базы и логин (переложить запись к другому адресу нельзя — не расшифруется)
export async function onecSeal(base: string, login: string, password: string) {
  const k = await key(), iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: aad(base, login) }, k.key, new TextEncoder().encode(password)));
  return { ct: b64(ct), iv: b64(iv), kid: k.kid };
}
export async function onecOpen(base: string, login: string, c: { ct: string; iv: string; kid?: string | null }) {
  const k = await key();
  if (c.kid && c.kid !== k.kid) throw new OnecError('bad_cred', 'Пароль «Робота» для этой 1С зашифрован другим ключом — задайте пароль заново');
  try { return new TextDecoder().decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: unb64(c.iv), additionalData: aad(base, login) }, k.key, unb64(c.ct))); }
  catch { throw new OnecError('bad_cred', 'Пароль «Робота» для этой 1С не расшифровывается — задайте пароль заново'); }
}

// Случайный пароль «Робота»: 24 знака, латиница и цифры без похожих 0 O 1 l I и без «:».
export function onecGenPassword(n = 24) {
  const abc = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789', out: string[] = [];
  while (out.length < n) { const r = crypto.getRandomValues(new Uint8Array(n * 2)); for (const x of r) if (x < 256 - (256 % abc.length) && out.length < n) out.push(abc[x % abc.length]); }
  return out.join('');
}

type Auth = { auth: string; own: boolean };
const cache = new Map<string, { at: number; p: Promise<Auth> }>();   // на минуту: роботы делают сотни запросов к одной базе

async function load(base: string): Promise<Auth> {
  const { data, error } = await db().rpc('onec_cred_get', { p_base: base });
  if (error) throw new OnecError('cred_read', 'Не удалось прочитать пароль «Робота» 1С: ' + error.message);
  const c = (data || {}) as any;
  if (c.status === 'ok' && c.ct && c.iv) {
    return { auth: basic(String(c.login), await onecOpen(base, String(c.login), c)), own: true };
  }
  if (c.common_off) throw new OnecError('no_secret', 'Пароль «Робота» для этой 1С не задан');
  if (!USER || !PASS) throw new OnecError('no_secret', NO_COMMON);   // пустой пароль = не задан (решение Жанны 09.12.2026)
  return { auth: basic(USER, PASS), own: false };
}
async function auth(base: string): Promise<Auth> {
  const now = Date.now(), c = cache.get(base);
  if (c && now - c.at < 60000) return c.p;
  const p = load(base); cache.set(base, { at: now, p });
  p.catch(() => cache.delete(base));
  return p;
}

// ---------- Пароль базы — только фирме, подтверждённой в этой базе (Жанна 11.12.2026 12:21, карточка 2026-12-11-parol-robota-po-firme) ----------
// Пароль «Робота» свой у базы, а не у фирмы. Фирма X с адресом чужой базы не должна получить через роботов и OData доступ к ней.
// Правило — одно, в SQL private.onec_firm_state: БИН фирмы среди организаций базы, или фирма сама подключала эту базу, или её подтвердил
// администратор ESEP. Здесь — одно место для всех функций: onecFirm(фирма, адрес) проверяет фирму и отдаёт адрес с меткой фирмы
// («#firm=<метка>»; метка — случайная, живёт только в памяти функции, по ней — id фирмы). Метку понимают onecFetch и onecAuthErr:
// каждый запрос снова сверяет фирму (кэш минута) — сняли подтверждение или сменили адрес, и следующий запрос уже не пройдёт.
// У базы со своим паролем запрос без метки фирмы — отказ (кроме o.base: проверка организаций базы и даты запрета у администратора ESEP).
// База на общем логине переходного периода — как раньше (метка не обязательна, отказ только при «БИН фирмы нет в базе»).
export const WRONG_BASE = 'Адрес 1С фирмы не совпадает с подключённой базой — подключите 1С заново';
const NO_FIRM = 'Запрос в 1С не по фирме — пароль «Робота» этой базы не выдаётся';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TAG = /#firm=([A-Za-z0-9_-]{32})$/;
const tagFirm = new Map<string, { company: string; base: string }>();   // метка → фирма и база
const tagOf = new Map<string, string>();                                // «фирма|база» → метка (одна на пару: память не растёт)
const firmCache = new Map<string, { at: number; p: Promise<void> }>();

async function firmLoad(company: string, base: string): Promise<void> {
  const { data, error } = await db().rpc('onec_firm_states', { p_ids: [company] });
  if (error) throw new OnecError('firm_read', 'Не удалось проверить фирму для 1С: ' + error.message);
  const r = ((data || []) as any[])[0];
  const st = String(r?.state || 'no_firm');
  if (st === 'no_firm') throw new OnecError('no_firm', 'Фирма не найдена');
  if (st === 'no_url') throw new OnecError('bad_url', BAD_URL);
  if (r.base !== base || st === 'wrong_base' || st === 'unconfirmed') {
    let host = '?'; try { host = new URL(base).host; } catch { /* без хоста */ }
    console.warn('onecFirm: wrong_base', company, host, st, r.base === base ? '' : 'адрес фирмы другой');
    throw new OnecError('wrong_base', WRONG_BASE);
  }
  // ok — подтверждена; common — у базы нет своего пароля (общий логин), как раньше
}
function firmGate(company: string, base: string): Promise<void> {
  const k = company + '|' + base, now = Date.now(), c = firmCache.get(k);
  if (c && now - c.at < 60000) return c.p;
  const p = firmLoad(company, base); firmCache.set(k, { at: now, p });
  p.catch(() => firmCache.delete(k));
  return p;
}
// Адрес 1С фирмы с меткой фирмы. Фирма не подтверждена в этой базе — OnecError('wrong_base', WRONG_BASE), пароль не выдаётся.
export async function onecFirm(company: string, url: string): Promise<string> {
  if (!UUID.test(String(company || ''))) throw new OnecError('no_firm', 'Не указана фирма');
  const base = onecBase(url);
  await firmGate(company, base);
  const k = company + '|' + base;
  let t = tagOf.get(k);
  if (!t) {
    t = b64(crypto.getRandomValues(new Uint8Array(24))).replace(/\+/g, '-').replace(/\//g, '_');
    tagOf.set(k, t); tagFirm.set(t, { company, base });
  }
  return base + '#firm=' + t;
}
// фирма по метке адреса (null — метки нет); чужая или неизвестная метка (например, «#firm=…», вписанная в адрес 1С) — отказ
function firmOf(url: string, base: string): string | null {
  const m = String(url || '').match(TAG);
  if (!m) { if (/#firm=/i.test(String(url || ''))) throw new OnecError('no_firm', NO_FIRM); return null; }
  const f = tagFirm.get(m[1]);
  if (!f || f.base !== base) throw new OnecError('no_firm', NO_FIRM);
  return f.company;
}
// доступ к базе: пароль базы + фирма (по метке) подтверждена; без метки — только база на общем логине или o.base
async function access(url: string, o: { base?: boolean } = {}): Promise<{ base: string; a: Auth }> {
  const base = onecBase(url), company = firmOf(url, base), a = await auth(base);
  if (company) await firmGate(company, base);
  else if (a.own && !o.base) throw new OnecError('no_firm', NO_FIRM);
  return { base, a };
}

// Готова ли 1С к запросу: '' — да, иначе понятный текст (адрес не https, пароль не задан, ключ, фирма не подтверждена в базе…). В 1С не ходит.
export async function onecAuthErr(url: string): Promise<string> {
  try { await access(url); return ''; } catch (e) { return (e as Error).message; }
}
// Есть ли у базы свой пароль (для текстов проверки связи)
export async function onecOwn(url: string): Promise<boolean> {
  try { return (await auth(onecBase(url))).own; } catch { return false; }
}

// Запрос в OData базы: путь после /odata/standard.odata/. Возвращает статус и текст ответа.
// Ошибки адреса и пароля — OnecError (в 1С при этом ничего не уходит); сеть и таймаут — как у fetch (AbortError).
// url — адрес от onecFirm (с меткой фирмы). o.base — запрос по базе, а не по фирме: только проверка организаций базы (onec-check)
// и даты запрета у администратора ESEP (onec-enroll daty_check); вызывающий сам отвечает за право.
export async function onecFetch(url: string, path: string, o: { method?: string; body?: unknown; accept?: boolean; ms?: number; base?: boolean } = {}): Promise<{ status: number; text: string }> {
  const { base, a } = await access(url, { base: o.base });
  // «../» в пути не должен увести пароль к соседней базе на том же сервере
  const b = new URL(base + '/'), u = new URL(base + '/odata/standard.odata/' + path);
  if (u.origin !== b.origin || !u.pathname.startsWith(b.pathname)) throw new OnecError('bad_url', 'Запрос не к адресу этой 1С');
  const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), o.ms ?? 50000);
  try {
    const r = await fetch(u.href, {
      method: o.method || 'GET', redirect: 'manual', signal: ctl.signal,
      headers: { ...(o.accept === false ? {} : { Accept: 'application/json' }), Authorization: a.auth, ...(o.body !== undefined ? { 'Content-Type': 'application/json' } : {}) },
      body: o.body !== undefined ? JSON.stringify(o.body) : undefined,
    });
    const text = await r.text().catch(() => '');
    if (r.status >= 300 && r.status < 400) throw new OnecError('redirect', 'Сервер 1С перенаправляет запрос на другой адрес — проверьте адрес 1С (https, порт)');
    if (r.status === 401) cache.delete(base);   // пароль могли сменить — в следующий раз перечитать
    return { status: r.status, text };
  } finally { clearTimeout(t); }
}

// Сохранить пароль базы (зашифрованным). Вызывает только сервер; в журнал (secret_log) — без пароля.
export async function onecCredPut(url: string, login: string, password: string, by: string | null): Promise<void> {
  const base = onecBase(url);
  if (!onecLoginOk(login) || !password) throw new OnecError('no_secret', 'Не задан логин или пароль, или в логине есть «:»');
  const e = await onecSeal(base, login, password);
  const { error } = await db().rpc('onec_cred_put', { p_base: base, p_login: login, p_ct: e.ct, p_iv: e.iv, p_kid: e.kid, p_by: by });
  if (error) throw new OnecError('cred_write', 'Не удалось сохранить пароль «Робота» 1С: ' + error.message);
  cache.delete(base);
  await onecVaultCopy(base, login, password);
}

// Копия пароля базы в хранилище ESEP (решение Жанны 10.12.2026, карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md):
// конверт под открытый ключ компьютера ESEP (AAD = onec|<база>|<kid>) → private.onec_vault_inbox; компьютер ESEP (vault-inbox.ps1)
// кладёт запись «1С Робот — <база>» в коллекцию «1С Робот». Вызывать везде, где пароль базы стал рабочим (onecCredPut, onec-enroll после
// onec_enroll_finish ok, «Отправить копии в хранилище»). Временный пароль не отправлять. Никогда не бросает: ошибка не ломает подключение 1С —
// текст (без пароля) в onec_cred.vault_err и журнал функции. Возвращает '', ONEC_VAULT_STALE или текст ошибки.
export const ONEC_VAULT_STALE = 'stale';   // ответ onecVaultCopy: пароль уже сменили, копию отправило новое подключение
// ctSha — sha256 шифротекста пароля, из которого сделана копия (только «Отправить копии»): пароль базы уже сменили — копию не кладём (stale).
export async function onecVaultCopy(base: string, login: string, password: string, ctSha: string | null = null): Promise<string> {
  try {
    if (!password || !onecLoginOk(login)) throw new Error('нет логина или пароля');
    const k = await inboxKey();
    const { data: firms } = await db().rpc('onec_vault_firms', { p_base: base });
    const env = await inboxSeal(k, 'onec|' + base + '|' + k.kid, { base, login, password, firms: String(firms || ''), at: new Date().toISOString() });
    const { data, error } = await db().rpc('onec_vault_put_checked', { p_base: base, p_kid: k.kid, p_env: env, p_ct_sha: ctSha });
    if (error) throw new Error(error.message);
    if ((data as any)?.stale) return ONEC_VAULT_STALE;   // пароль сменило новое подключение — оно само отправило копию нового пароля
    if (!(data as any)?.ok) throw new Error(String((data as any)?.error || 'конверт не принят'));
    return '';
  } catch (e) {
    const t = 'копия в хранилище не отправлена: ' + String((e as Error)?.message || e).slice(0, 200);
    let host = '?'; try { host = new URL(base).host; } catch { /* адрес не разобрался — без хоста */ }
    console.log('onec vault copy', host, t);
    try { await db().rpc('onec_vault_put_error', { p_base: base, p_text: t }); } catch { /* запасная запись не вышла — останется в журнале функции */ }
    return t;
  }
}
// Проверить логин и пароль на базе, ничего не сохраняя (только GET корня OData, без переадресаций)
export async function onecTry(url: string, login: string, password: string): Promise<number> {
  return (await onecTryGet(url, login, password, '?$format=json', false)).status;
}
// То же, но любой путь OData и с текстом ответа (подключение обработкой: проверка нового пароля до сохранения).
// Переадресация — статус 3xx, по ней не идём. Перед отправкой пароля — имя хоста не должно вести во внутреннюю сеть (onecHostPublic).
export async function onecTryGet(url: string, login: string, password: string, path: string, withText = true): Promise<{ status: number; text: string }> {
  if (!onecLoginOk(login)) throw new OnecError('no_secret', 'Логин «Робота» пустой или содержит «:»');
  const base = onecBase(url);
  await onecHostPublic(base);
  const b = new URL(base + '/'), u = new URL(base + '/odata/standard.odata/' + path);
  if (u.origin !== b.origin || !u.pathname.startsWith(b.pathname)) throw new OnecError('bad_url', 'Запрос не к адресу этой 1С');
  const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 20000);
  try {
    const r = await fetch(u.href, { headers: { Accept: 'application/json', Authorization: basic(login, password) }, redirect: 'manual', signal: ctl.signal });
    if (!withText || (r.status >= 300 && r.status < 400)) { await r.body?.cancel().catch(() => {}); return { status: r.status, text: '' }; }
    return { status: r.status, text: await r.text().catch(() => '') };
  } finally { clearTimeout(t); }
}

// Имя сервера 1С не должно вести во внутреннюю сеть (127.0.0.1.nip.io, *.localhost, своя A-запись 10.x — замечание 4 контролёра):
// на db.esepx.kz это был бы запрос с паролем к соседним службам. DNS не ответил или адрес частный — отказ.
// Проверяется при каждом вызове, без кэша (замечание 4 контролёра). Остаётся окно «DNS сменился между проверкой и запросом» (rebinding):
// fetch резолвит имя заново; полностью закрывается только подключением по проверенному IP — в «Рисках» карточки.
function ip4Private(a: number, b: number, c: number): boolean {
  return a === 0 || a === 10 || a === 127 || a >= 224 || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 192 && b === 0 && c === 0) || (a === 198 && (b === 18 || b === 19));
}
function ip4Parse(s: string): number[] | null {
  const m = s.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (!m) return null;
  const o = m.slice(1).map(Number);
  return o.every((x) => x <= 255) ? o : null;
}
// IPv6 → 8 чисел по 16 бит (сжатая «::» и полная запись, хвост a.b.c.d, зона «%eth0», скобки); не адрес — null
function ip6Parse(ip: string): number[] | null {
  let s = ip.toLowerCase().trim().replace(/^\[|\]$/g, '').replace(/%.*$/, '');
  const tail: number[] = [];
  const m4 = s.match(/^(.*:)(\d{1,3}(?:\.\d{1,3}){3})$/);
  if (m4) {
    const o = ip4Parse(m4[2]); if (!o) return null;
    tail.push((o[0] << 8) | o[1], (o[2] << 8) | o[3]);
    s = m4[1].endsWith('::') ? m4[1] : m4[1].slice(0, -1);
  }
  const hex = (p: string) => (/^[0-9a-f]{1,4}$/.test(p) ? parseInt(p, 16) : NaN);
  const halves = s.split('::');
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(':').map(hex) : [];
  const rest = halves.length === 2 && halves[1] ? halves[1].split(':').map(hex) : [];
  if ([...head, ...rest].some(Number.isNaN)) return null;
  const n = head.length + rest.length + tail.length;
  if (halves.length === 1 ? n !== 8 : n > 7) return null;
  return [...head, ...Array(8 - n).fill(0), ...rest, ...tail];
}
// Встроенный IPv4: ::ffff:a.b.c.d (IPv4-mapped, ровно ::ffff:0:0/96), 64:ff9b::a.b.c.d (NAT64/DNS64, RFC 6052)
// и 2002:AABB:CCDD::/48 (6to4, IPv4 в h[1], h[2]) — решаем по этому IPv4
function ip6Embedded4(h: number[]): number[] | null {
  const v4 = (x: number, y: number) => [x >> 8, x & 255, y >> 8, y & 255];
  if (h.slice(0, 5).every((x) => x === 0) && h[5] === 0xffff) return v4(h[6], h[7]);
  if (h[0] === 0x64 && h[1] === 0xff9b && h.slice(2, 6).every((x) => x === 0)) return v4(h[6], h[7]);
  if (h[0] === 0x2002) return v4(h[1], h[2]);
  return null;
}
function ipPrivate(ip: string): boolean {
  const o4 = ip4Parse(ip.trim());
  if (o4) return ip4Private(o4[0], o4[1], o4[2]);
  const h = ip6Parse(ip);
  if (!h) return true;   // не похоже на адрес — считаем опасным
  const e4 = ip6Embedded4(h);
  if (e4) return ip4Private(e4[0], e4[1], e4[2]);
  return h.slice(0, 5).every((x) => x === 0) ||              // ::/80 кроме ::ffff:0:0/96: ::, ::1, ::a.b.c.d (IPv4-compatible) и прочее
    (h.slice(0, 4).every((x) => x === 0) && h[4] === 0xffff) ||   // ::ffff:0:0:0/96 (SIIT) и прочее в ::ffff:…/80
    (h[0] & 0xfe00) === 0xfc00 || (h[0] & 0xffc0) === 0xfe80 || (h[0] & 0xffc0) === 0xfec0 || (h[0] & 0xff00) === 0xff00 ||   // fc00::/7, fe80::/10, fec0::/10, ff00::/8
    (h[0] === 0x100 && h.slice(1, 4).every((x) => x === 0)) ||   // 100::/64 (discard)
    (h[0] === 0x64 && h[1] === 0xff9b) ||                     // 64:ff9b:1::/48 — местный NAT64 (RFC 8215) и прочее в 64:ff9b, кроме ::/96
    (h[0] === 0x2001 && h[1] === 0x0db8);                     // документация
}
// Отказ по частному адресу — и при частной AAAA рядом с публичными A: fetch в Deno (hyper, getaddrinfo + happy eyeballs)
// может пойти по любому адресу из списка, в том числе по IPv6. Адреса NAT64/IPv4-mapped решаются по встроенному IPv4 (ipPrivate).
export async function onecHostPublic(base: string): Promise<void> {
  const host = new URL(base).hostname;
  const ips: string[] = [];
  for (const t of ['A', 'AAAA'] as const) {
    try { ips.push(...((await Deno.resolveDns(host, t)) as string[])); }
    catch (e) {
      // «нет записей такого типа» — нормально (у многих нет AAAA); остальное — не знаем, куда ведёт имя
      if (!(e instanceof Deno.errors.NotFound) && !/no ?data|not ?found|nxdomain|no records/i.test(String((e as Error)?.message))) throw new OnecError('dns', 'Не удалось проверить адрес сервера 1С (DNS) — попробуйте ещё раз');
    }
  }
  onecIpsCheck(host, ips);
}
// link-local fe80::/10 без зоны («%eth0»): из DNS зона не приходит, а connect() к fe80:: без scope_id в Linux — EINVAL,
// так что fetch по такому адресу не подключится (hyper-util перебирает адреса и уходит на следующий, в т. ч. на IPv4).
// Пример: VCI опубликовал для vc07.vci.kz AAAA fe80::225:90ff:fef5:3b32 при публичной A (бой, 11.12.2026).
// Такие адреса пропускаем, если остался хотя бы один публичный адрес и других частных нет; только link-local — отказ.
function ipLinkLocalNoZone(ip: string): boolean {
  if (ip.includes('%')) return false;
  const h = ip6Parse(ip);
  return !!h && (h[0] & 0xffc0) === 0xfe80;
}
function onecIpsCheck(host: string, ips: string[]): void {
  if (!ips.length) throw new OnecError('dns', 'Адрес сервера 1С не найден — проверьте адрес 1С');
  const ll = ips.filter(ipLinkLocalNoZone);
  const rest = ips.filter((ip) => !ipLinkLocalNoZone(ip));
  const bad = rest.length ? rest.filter(ipPrivate) : ll;
  if (bad.length) {
    console.warn('onecHostPublic: private_host', host, 'ips=', ips.join(', '), 'private=', bad.join(', '));
    throw new OnecError('private_host', `Адрес 1С ведёт во внутреннюю сеть (${host} → ${bad.join(', ')}) — такой адрес не подходит`);
  }
  if (ll.length) console.warn('onecHostPublic: link-local пропущен', host, 'ips=', ips.join(', '), 'link-local=', ll.join(', '));
}
export const _onecTest = { ipPrivate, ip6Parse, onecIpsCheck, firmOf };
