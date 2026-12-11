// Подключение роботов ESEP к 1С «в один клик» (этап 2 карточки docs/tasks/2026-12-09-parol-robota-1c.md, решения Жанны 09.12.2026).
// Кабинет выдаёт одноразовый код → обработка «Подключение ESEP» (ops/1c/esep-connect) в 1С клиента по коду получает пароль «Робота»,
// ставит его сама и сообщает «готово» → сервер проверяет OData новым паролем и только тогда сохраняет пароль базы (private.onec_cred, ok).
// Пароль генерирует сервер; клиенту и сотрудникам не показывается (кроме способа «вручную» — один раз), копия — в защищённом хранилище ESEP
// (onecVaultCopy, решение Жанны 10.12.2026). В ответах — только в одном ответе claim (обработке), в логи и журналы не пишется.
//
// Действия:
//   start  { company_id }                 — кабинет, вход обязателен; владелец/главбух/сопровождение фирмы (req_edit) или администратор ESEP.
//                                           Ответ: код (30 минут), ссылка esep1c://connect/<база>?c=<код> для помощника.
//   report { code, step, text?, info? }   — обработка: 'opened' (открылась), 'not_admin' (вошёл не администратор), 'error'.
//   esf_plan { code, conn }               — обработка (план до «Подключить», 11.12.2026): фирмы этой базы для профиля ИС ЭСФ «Робот» —
//                                           БИН, название, вид, причина «не создать» (issue), нет пароля ИС ЭСФ (no_pass). Без ИИН, код не тратится.
//   claim  { code, conn }                 — обработка: conn = СтрокаСоединенияИнформационнойБазы(); база должна совпасть с базой кода.
//                                           Один раз. Ответ: логин и новый пароль; esf — фирмы базы с ИИН владельца ключа ЭЦП
//                                           (профиль ИС ЭСФ «Робот», карточка 2026-12-11-profil-is-esf; ИИН — только здесь и в claim_manual).
//   peek   { hash, base }                 — помощник ESEP (esep-open-1c.js) до запуска 1С, без входа: hash = sha256 кода; ответ {ok} —
//                                           код живой и выдан на этот адрес базы. Код не тратится (11.12.2026, вместо вопроса «Да/Нет»).
//   finish { code, ok?, text?, info? }    — обработка: пароль поставлен (ok) или нет (text). Сервер сам идёт в OData новым паролем.
//   recheck { company_id }                — кабинет (вход, req_edit): «Проверить ещё раз» — повторная проверка последнего выданного пароля (до 24 часов).
//   claim_manual { code }                 — запасной путь «вручную»: кабинет (вход, req_edit) показывает пароль один раз, пользователь вводит его в 1С;
//                                           потом кабинет вызывает finish тем же кодом.
//   vault_backfill {}                     — только администратор ESEP («Управление» → «Доступ к 1С» → «Отправить копии в хранилище»): базы с рабочим
//                                           паролем без принятой копии → копия в хранилище ESEP (onecVaultCopy). Ответ: сколько отправлено, ошибки без паролей.
//   daty_check { base }                   — только администратор ESEP («Управление» → «Доступ к 1С» → «Проверить» у базы, 11.12.2026): только ЧТЕНИЕ 1С; итог — onec_cred.daty_ok
//                                           «Даты запрета изменения», «Применять дату запрета для полных прав» и записей регистра ДатыЗапретаИзменения
//                                           («для всех пользователей» и личных «Робота»). Ответ: {ok, steps:[{ok, text}]}. Галочки клиента не трогаем
//                                           (решение Жанны 11.12.2026 10:27; логика — _shared/daty_zapreta.ts).
// Ошибки по коду одинаковые («код не подходит или устарел») — не раскрывают, есть ли такой код.
// Сверка ws= в claim защищает только от запуска «не в той базе» по ошибке: строку соединения присылает сам держатель кода.
// Защита держится на секретности одноразового кода (192 бита, 30 минут, в базе только хеш). Базу, где есть и чужие фирмы, подключает любой
// с req_edit у своей фирмы (решение Жанны 11.12.2026): вход в 1С администратором для запуска обработки доказывает право менять пароль «Робота»
// этой базы — и только его. ИИН/ФИО владельцев ключей ЭЦП отдаются лишь по фирмам, где у выдавшего код есть req_edit (onec_enroll_esf,
// остальным — issue not_mine); список организаций базы (org_bins) пишется только по OData в verify, не по присланному в claim.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { onecBase, onecGenPassword, onecSeal, onecOpen, onecTryGet, onecHostPublic, onecVaultCopy, ONEC_VAULT_STALE } from '../_shared/onec_auth.ts';
import { datyCheck } from '../_shared/daty_zapreta.ts';
import { binOf, cleanBins, orgBins, wrongBaseText } from '../_shared/onec_orgs.ts';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' } });
const LOGIN = 'Робот';
const BAD_CODE = 'Код подключения не подходит или устарел — нажмите «Подключить роботов ESEP» в кабинете ещё раз';
// тест и бой различаются приставкой кода: обработка по ней выбирает адрес сервера ESEP (адреса зашиты в обработку)
const IS_TEST = /ovupvwfxkueisrdputys/.test(Deno.env.get('SUPABASE_URL') || '');
const PREFIX = IS_TEST ? 't-' : 'p-';
const CODE_RE = /^[pt]-[A-Za-z0-9_-]{32}$/;
// путь, который понимает помощник esep-open-1c.js (иначе — только «Скачать обработку»)
const HELPER_RE = /^[a-z0-9.-]+(:\d+)?(\/[A-Za-z0-9_\-.\/]*)?$/;

const srv = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });

async function sha(s: string) {
  const h = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)));
  return [...h].map((x) => x.toString(16).padStart(2, '0')).join('');
}
function newCode() {
  const b = crypto.getRandomValues(new Uint8Array(24)); let s = ''; b.forEach((x) => (s += String.fromCharCode(x)));
  return PREFIX + btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
// пароль для 1С: 24 знака, обязательно есть строчная, заглавная и цифра (политика сложности паролей 1С)
function newPassword() {
  for (;;) { const p = onecGenPassword(24); if (/[a-z]/.test(p) && /[A-Z]/.test(p) && /[2-9]/.test(p)) return p; }
}
const clip = (s: unknown, n: number) => String(s ?? '').replace(/[\x00-\x1f\x7f]/g, ' ').slice(0, n);
// info от обработки: только короткие строки (названия профилей и т. п.), не больше 20 штук
function cleanInfo(x: any) {
  if (!x || typeof x !== 'object') return null;
  const arr = (v: any) => Array.isArray(v) ? v.slice(0, 20).map((s) => clip(s, 120)) : [];
  // must_change / pwd_days — обработка с 10.12.2026: требует ли 1С у «Робота» смену пароля при входе, срок действия пароля (дней, 0 — нет)
  const days = Number(x.pwd_days);
  // full — обработка с 11.12.2026: дала ли «Роботу» «Администратор» (полные права); esf_profile — нашла ли профиль ИС ЭСФ «Робота» (ok / missing / unknown)
  // esf — обработка с профилем ИС ЭСФ (11.12.2026): итог по каждой фирме базы [{bin, st}] — только БИН и код, без ИИН; нет поля — старая обработка
  const esf = Array.isArray(x.esf) ? cleanEsf(x.esf) : undefined;
  // done — обработка с 11.12.2026 (короткие тексты): что сделано и технические замечания — для администратора ESEP, клиенту не показываются
  const done = Array.isArray(x.done) ? x.done.slice(0, 40).map((s: unknown) => clip(s, 400)) : undefined;
  return { ...(done ? { done } : {}), removed: arr(x.removed), profiles: arr(x.profiles), notes: Array.isArray(x.notes) ? x.notes.slice(0, 20).map((s: unknown) => clip(s, 300)) : [], user: clip(x.user, 20), platform: clip(x.platform, 40),
    must_change: x.must_change === true, pwd_days: Number.isFinite(days) && days > 0 ? Math.min(Math.floor(days), 100000) : 0,
    full: x.full === true, esf_profile: clip(x.esf_profile, 20), ...(esf ? { esf } : {}) };
}
// итог обработки по профилю ИС ЭСФ «Робот»: что создано, что нет и почему (до 20 фирм)
// not_mine — фирма другого владельца базы: профиль не создавался; «чужие» фирмы onec_cred_esf определяет сам по коду и хранит их прежний итог
const ESF_ST = ['created', 'updated', 'ok', 'no_iin', 'no_key', 'wrong_owner', 'not_director', 'no_director', 'no_org', 'not_mine', 'error'];
function cleanEsf(a: any[]) {
  return a.slice(0, 20).map((r) => ({ bin: String(r?.bin ?? '').replace(/\D/g, '').slice(0, 12), st: ESF_ST.includes(String(r?.st)) ? String(r.st) : 'error' }))
    .filter((r) => r.bin.length === 12);
}
// фирмы базы кода для профиля ИС ЭСФ (SQL onec_enroll_esf): с ИИН — только обработке в claim / кабинету в claim_manual, иначе без него
// (чужие фирмы базы — где у выдавшего код нет req_edit — только {bin, issue:'not_mine'}: без названия, ИИН, ФИО, no_pass)
async function esfFirms(hash: string, withIin: boolean) {
  const { data } = await srv.rpc('onec_enroll_esf', { p_hash: hash });
  return (Array.isArray(data) ? data : []).map((f: any) => f.issue === 'not_mine' ? { bin: String(f.bin || ''), issue: 'not_mine' } : ({
    bin: String(f.bin || ''), name: clip(f.name, 200), kind: f.kind === 'ip' ? 'ip' : 'too', no_pass: f.no_pass === true,
    ...(f.issue ? { issue: String(f.issue) } : {}),
    ...(withIin && !f.issue && /^\d{12}$/.test(String(f.iin || '')) ? { iin: String(f.iin), owner: clip(f.owner, 200) } : {}),
  }));
}
// IP клиента для лимита peek — только то, что поставил наш прокси, а не то, что прислал клиент:
//   облако Supabase (тест) — cf-connecting-ip (его перезаписывает Cloudflare);
//   db.esepx.kz — Caddy заменяет пришедший X-Forwarded-For адресом клиента, Kong дописывает адрес Caddy (внутренний) →
//   берём самый правый не внутренний адрес X-Forwarded-For (то, что клиент мог дописать слева, не учитывается).
// Нет адреса — '' (тогда только лимит на код, без общего счётчика).
const IS_CLOUD = /\.supabase\.co/.test(Deno.env.get('SUPABASE_URL') || '');
const PRIVATE_IP = /^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.|::1$|::ffff:(10|127|192\.168|172\.(1[6-9]|2\d|3[01]))\.|f[cd][0-9a-f]{2}:|fe80:)/i;
const IP_RE = /^[0-9a-f.:]{3,45}$/i;
function clientIp(req: Request): string {
  if (IS_CLOUD) { const cf = String(req.headers.get('cf-connecting-ip') || '').trim(); return IP_RE.test(cf) ? cf : ''; }
  const xs = String(req.headers.get('x-forwarded-for') || '').split(',').map((x) => x.trim()).filter((x) => IP_RE.test(x));
  for (let i = xs.length - 1; i >= 0; i--) if (!PRIVATE_IP.test(xs[i])) return xs[i];
  return '';
}
// база из строки соединения 1С: ws="https://…/база"; (файловая или серверная база — null)
function connBase(conn: string): string | null {
  const m = /(?:^|;)\s*ws\s*=\s*"([^"]*)"/i.exec(String(conn || ''));
  if (!m) return null;
  try { return onecBase(m[1]); } catch { return null; }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return j({ ok: false, error: 'POST' }, 405);
  try {
    const p = await req.json().catch(() => ({} as any));
    const action = String(p.action || '');

    if (action === 'start') {
      const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
      const { data: u } = await sbUser.auth.getUser();
      if (!u?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
      const id = String(p.company_id || '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return j({ ok: false, error: 'Не указана фирма' }, 400);
      const [{ data: adm }, { data: can }] = await Promise.all([sbUser.rpc('am_i_admin'), sbUser.rpc('firm_can', { p_company: id, p_action: 'req_edit' })]);
      if (!adm && !can) return j({ ok: false, error: 'Подключать роботов к 1С могут владелец, главный бухгалтер и сопровождение фирмы' }, 403);
      const { data: f } = await srv.from('companies').select('onec_url').eq('id', id).maybeSingle();
      if (!f || !f.onec_url) return j({ ok: false, error: 'Сначала укажите адрес облачной 1С в «Карточке фирмы» и сохраните' });
      let base: string;
      try { base = onecBase(f.onec_url); await onecHostPublic(base); } catch (e) { return j({ ok: false, error: (e as Error).message }); }
      const code = newCode();
      const { data: r, error } = await srv.rpc('onec_enroll_start', { p_company: id, p_user: u.user.id, p_hash: await sha(code), p_base: base });
      if (error) return j({ ok: false, error: 'Не удалось начать подключение: ' + error.message });
      if (!r?.ok) return j({ ok: false, error: r?.error || 'Не удалось начать подключение' });
      const addr = base.slice('https://'.length);
      return j({ ok: true, code, expires_at: r.expires_at, base, link: HELPER_RE.test(addr) ? 'esep1c://connect/' + addr + '?c=' + code : null });
    }

    // «Проверить ещё раз» из кабинета: пароль в 1С уже сменён, а проверка сервером не прошла (сеть, тайм-аут) — без кода, по фирме
    if (action === 'recheck') {
      const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
      const { data: u } = await sbUser.auth.getUser();
      if (!u?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
      const id = String(p.company_id || '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return j({ ok: false, error: 'Не указана фирма' }, 400);
      const [{ data: adm }, { data: can }] = await Promise.all([sbUser.rpc('am_i_admin'), sbUser.rpc('firm_can', { p_company: id, p_action: 'req_edit' })]);
      if (!adm && !can) return j({ ok: false, error: 'Нет доступа' }, 403);
      // не чаще раза в 30 секунд и не больше 10 в час (каждая проверка — вход «Робота» в 1С)
      const { data: rc } = await srv.rpc('onec_enroll_recheck', { p_company: id });
      if (!rc?.ok) return j({ ok: false, error: rc?.error || 'Проверять нечего — нажмите «Подключить роботов ESEP» ещё раз' });
      return j(await verify(String(rc.hash), null));
    }

    // «Отправить копии в хранилище» (решение Жанны 10.12.2026): уже подключённые базы — копия пароля «Робота» компьютеру ESEP
    if (action === 'vault_backfill') {
      const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
      const { data: u } = await sbUser.auth.getUser();
      if (!u?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
      const { data: adm } = await sbUser.rpc('am_i_admin');
      if (!adm) return j({ ok: false, error: 'Только для администратора ESEP' }, 403);
      const { data: need, error } = await srv.rpc('onec_vault_need');
      if (error) return j({ ok: false, error: 'Не удалось прочитать базы: ' + error.message });
      let sent = 0, stale = 0; const errors: string[] = [];
      for (const c of (Array.isArray(need) ? need : []) as any[]) {
        const host = (() => { try { return new URL(String(c.base)).host; } catch { return '?'; } })();
        let pass = '';
        try { pass = await onecOpen(String(c.base), String(c.login), { ct: c.ct, iv: c.iv, kid: c.kid }); }
        catch (x) { errors.push(host + ': ' + (x as Error).message); await srv.rpc('onec_vault_put_error', { p_base: c.base, p_text: 'копия не отправлена: ' + (x as Error).message }); continue; }
        const t = await onecVaultCopy(String(c.base), String(c.login), pass, String(c.ct_sha || '') || null);
        pass = '';
        if (t === ONEC_VAULT_STALE) stale++; else if (t) errors.push(host + ': ' + t); else sent++;
      }
      return j({ ok: true, sent, stale, errors });
    }

    // «Проверить даты запрета» (решение Жанны 11.12.2026 10:27): только чтение — применяются ли даты к полным правам, есть ли у «Робота» своя дата
    if (action === 'daty_check') {
      const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
      const { data: u } = await sbUser.auth.getUser();
      if (!u?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
      const { data: adm } = await sbUser.rpc('am_i_admin');
      if (!adm) return j({ ok: false, error: 'Только для администратора ESEP' }, 403);
      let base: string;
      try { base = onecBase(String(p.base || '')); } catch (e) { return j({ ok: false, error: (e as Error).message }); }
      const { data: cs, error: ce } = await srv.from('companies').select('onec_url').not('onec_url', 'is', null).range(0, 9999);
      if (ce) return j({ ok: false, error: ce.message });
      if (!(cs ?? []).some((c: any) => { try { return onecBase(String(c.onec_url)) === base; } catch { return false; } })) return j({ ok: false, error: 'Этой 1С нет у фирм кабинета' });
      try { await onecHostPublic(base); } catch (e) { return j({ ok: false, error: (e as Error).message }); }
      try {
        const r = await datyCheck(base);
        console.log('onec-enroll daty_check', new URL(base).host, r.ok ? 'ok' : 'error');
        // итог — у базы (список «Подключить 1С заново»); прочитать не удалось — итог не записываем, чтобы не пугать
        if (r.ok || !(r.steps || []).some((x: any) => /не удалось/.test(String(x.text || '')))) await srv.rpc('onec_cred_daty', { p_base: base, p_ok: !!r.ok });
        return j(r);
      } catch (e) { return j({ ok: false, error: String((e as Error).message || e), steps: [] }); }
    }
    // помощник ESEP до запуска 1С (11.12.2026): код живой и выдан на этот адрес? Присылает sha256 кода, не сам код; ответ — только ok.
    // Код не тратится; лимиты — в SQL onec_enroll_peek (IP — только как sha256, 20 за 10 минут; IP не определён — только лимит 10 проверок на код).
    if (action === 'peek') {
      const hash = String(p.hash || '').toLowerCase();
      let base: string;
      try { base = onecBase(String(p.base || '')); } catch { return j({ ok: false }); }
      if (!/^[0-9a-f]{64}$/.test(hash)) return j({ ok: false });
      const ip = clientIp(req);
      const { data } = await srv.rpc('onec_enroll_peek', { p_hash: hash, p_base: base, p_ip_hash: ip ? await sha('peek:' + ip) : null });
      return j({ ok: data === true });
    }

    // дальше — по коду (обработка из 1С — без входа в кабинет)
    const code = String(p.code || '');
    if (!CODE_RE.test(code) || !code.startsWith(PREFIX)) return j({ ok: false, error: BAD_CODE });
    const hash = await sha(code);

    // запасной путь «вручную» (путь Б, решение Жанны 09.12.2026): пароль показывается в кабинете один раз, пользователь вводит его в 1С сам.
    // Только с входом в кабинет и правом req_edit фирмы кода; базу сверить нельзя (обработки нет) — пароль пишется к базе кода.
    if (action === 'claim_manual') {
      const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
      const { data: u } = await sbUser.auth.getUser();
      if (!u?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
      const { data: e } = await srv.rpc('onec_enroll_get', { p_hash: hash });
      if (!e || e.expired || e.claimed_at) return j({ ok: false, error: BAD_CODE });
      const [{ data: adm }, { data: can }] = await Promise.all([sbUser.rpc('am_i_admin'), sbUser.rpc('firm_can', { p_company: e.company_id, p_action: 'req_edit' })]);
      if (!adm && !can) return j({ ok: false, error: BAD_CODE });
      try { await onecHostPublic(e.base); } catch (x) { return j({ ok: false, error: (x as Error).message }); }
      const pass = newPassword();
      const s = await onecSeal(e.base, LOGIN, pass);
      const { data: c } = await srv.rpc('onec_enroll_claim', { p_hash: hash, p_base: e.base, p_login: LOGIN, p_ct: s.ct, p_iv: s.iv, p_kid: s.kid });
      if (!c?.ok) return j({ ok: false, error: BAD_CODE });
      // способ «вручную»: какие профили отметил пользователь, сервер не видит (OData прав не показывает) — права «Робота» по инструкции (verify)
      await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'opened', p_error: null, p_info: { manual: true } });
      // профиль ИС ЭСФ «Робот» вручную — шаг инструкции: ИИН владельца ключа (его и так видит req_edit в блоке «ЭЦП»)
      return j({ ok: true, login: LOGIN, password: pass, esf: await esfFirms(hash, true) });
    }

    if (action === 'report') {
      const step = String(p.step || '');
      if (!['opened', 'not_admin', 'error'].includes(step)) return j({ ok: false, error: 'Неизвестный шаг' }, 400);
      const { data } = await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: step, p_error: clip(p.text, 500) || null, p_info: cleanInfo(p.info) });
      return j({ ok: !!data?.ok, ...(data?.ok ? {} : { error: BAD_CODE }) });
    }

    // план обработки до «Подключить»: для каких фирм будет создан профиль ИС ЭСФ «Робот» — без ИИН, код не тратится
    if (action === 'esf_plan') {
      const { data: e } = await srv.rpc('onec_enroll_get', { p_hash: hash });
      if (!e || e.expired || e.claimed_at) return j({ ok: false, error: BAD_CODE });
      const cb = connBase(String(p.conn || ''));
      if (!cb || cb.toLowerCase() !== String(e.base).toLowerCase()) return j({ ok: false, error: 'Обработка запущена не в той базе 1С: код выдан для ' + e.base + '.' });
      return j({ ok: true, firms: await esfFirms(hash, false) });
    }

    if (action === 'claim') {
      const { data: e } = await srv.rpc('onec_enroll_get', { p_hash: hash });
      if (!e || e.expired || e.claimed_at) return j({ ok: false, error: BAD_CODE });
      const cb = connBase(String(p.conn || ''));
      if (!cb || cb.toLowerCase() !== String(e.base).toLowerCase()) {
        await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'error', p_error: 'Обработка запущена не в той базе 1С', p_info: null });
        return j({ ok: false, error: 'Обработка запущена не в той базе 1С: код выдан для ' + e.base + '. Откройте эту базу и запустите обработку в ней.' });
      }
      try { await onecHostPublic(e.base); } catch (x) { return j({ ok: false, error: (x as Error).message }); }
      // фирма кода должна быть среди организаций этой базы (решение Жанны 11.12.2026 11:10) — сверка ДО выдачи пароля.
      // bins — БИН/ИИН организаций базы от обработки (с 11.12.2026); старая обработка их не шлёт — сверка по OData в verify
      const bins = cleanBins(p.bins);
      if (bins && bins.length) {
        const { data: co } = await srv.from('companies').select('bin').eq('id', e.company_id).maybeSingle();
        const b = binOf(co?.bin);
        if (/^\d{12}$/.test(b) && !bins.includes(b)) {
          const t = wrongBaseText(b);
          await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'error', p_error: t, p_info: null });
          return j({ ok: false, error: t + ' Пароль «Робота» не выдан, в базе ничего не изменено.' });
        }
      }
      const pass = newPassword();
      const s = await onecSeal(e.base, LOGIN, pass);
      const { data: c } = await srv.rpc('onec_enroll_claim', { p_hash: hash, p_base: e.base, p_login: LOGIN, p_ct: s.ct, p_iv: s.iv, p_kid: s.kid });
      if (!c?.ok) return j({ ok: false, error: BAD_CODE });
      // присланные bins только сверяются (выше): список организаций базы (org_bins) пишет verify — по OData, а не по словам клиента
      return j({ ok: true, login: LOGIN, password: pass, esf: await esfFirms(hash, true) });
    }

    if (action === 'finish') {
      const info = cleanInfo(p.info);
      if (info) await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'opened', p_error: null, p_info: info });   // шаг не меняется, сохраняется отчёт обработки
      if (p.ok === false) {
        const { data } = await srv.rpc('onec_enroll_finish', { p_hash: hash, p_ok: false, p_error: clip(p.text, 500) || 'Обработка не смогла поставить пароль' });
        return j({ ok: !!data?.ok, ...(data?.ok ? {} : { error: BAD_CODE }) });
      }
      return j(await verify(hash, info));
    }

    return j({ ok: false, error: 'Неизвестное действие' }, 400);
  } catch (e) {
    return j({ ok: false, error: 'Ошибка сервера ESEP: ' + clip((e as Error).message, 200) });
  }
});

// Проверка нового пароля сервером: OData «Роботом» с временным паролем. 1С приняла логин и пароль (200 или 403) — пароль становится рабочим:
// он в 1С уже стоит, терять его нельзя (замечание 2 контролёра). Не приняла / сеть / тайм-аут — код в шаге error, временный пароль
// живёт до 24 часов: «Проверить ещё раз» в кабинете (recheck) или повторный finish обработки.
const AGAIN = ' Пароль «Робота» в 1С уже новый — нажмите в кабинете ESEP «Проверить ещё раз», иначе роботы не смогут войти в 1С.';
async function verify(hash: string, info: ReturnType<typeof cleanInfo>) {
  const { data: t } = await srv.rpc('onec_enroll_tmp', { p_hash: hash });
  if (!t || !t.ct) return { ok: false, error: BAD_CODE };
  const fail = async (text: string) => { await srv.rpc('onec_enroll_finish', { p_hash: hash, p_ok: false, p_error: text }); return { ok: false, error: text, again: true }; };
  let pass: string;
  try { pass = await onecOpen(t.base, t.login, { ct: t.ct, iv: t.iv, kid: t.kid }); } catch (x) { return fail((x as Error).message); }
  let r;
  try { r = await onecTryGet(t.base, t.login, pass, '?$format=json'); }
  catch (x) { const e = x as Error; return fail((e.name === 'OnecError' ? e.message : e.name === 'AbortError' ? '1С не ответила серверу ESEP за 20 секунд.' : '1С недоступна с сервера ESEP: ' + clip(e.message, 200) + '.') + AGAIN); }
  if (r.status === 401) return fail('1С не приняла новый пароль «Робота».' + AGAIN + ' Если повторится — напишите в ESEP.');
  if (r.status >= 300 && r.status < 400) return fail('Сервер 1С перенаправляет запрос — проверьте адрес 1С в «Карточке фирмы».' + AGAIN);
  // 403 = «1С приняла логин и пароль, прав нет» — только если ответ похож на ошибку OData самой 1С (не WAF/nginx облака; круг 2, замечание 3)
  if (r.status === 403 && !/"odata\.error"|<m:error/i.test(r.text)) return fail('Сервер 1С отказал в доступе (403) не от имени 1С — возможно, адрес сервера ESEP закрыт у хостера 1С.' + AGAIN);
  if (r.status !== 200 && r.status !== 403) return fail('OData 1С ответила ошибкой ' + r.status + ' — проверьте, что в публикации базы включена OData.' + AGAIN);
  const warn: string[] = [];
  let cred = '', orgs: string[] | null = null;
  // находка 10.12.2026 (trever): OData пускает, а обычный вход «Робота» (так входит UiPath) 1С останавливает окном «Смена пароля».
  // Обработка снимает это требование сама; если не смогла — не «подключён», а понятная ошибка. Пароль остаётся во временных (24 часа).
  if (info && info.must_change) return fail('1С требует у «Робота» сменить пароль при входе — роботы на этом остановятся. Снимите у «Робота» галочку «Потребовать установку пароля при входе» (1С: Администрирование → Настройки пользователей и прав → Пользователи → «Робот») и нажмите в кабинете ESEP «Проверить ещё раз».');
  if (info && info.pwd_days > 0) warn.push('В 1С задан срок действия паролей — ' + info.pwd_days + ' дн.: потом 1С потребует у «Робота» новый пароль, и роботы остановятся. Уберите срок действия паролей в настройках входа 1С или напишите в ESEP.');
  if (r.status === 403) {
    cred = 'Нет прав OData — добавьте «Роботу» профиль «Робот ESEP» (роль «Удаленный доступ (OData)»)';
    warn.push('У «Робота» нет права «Удаленный доступ (OData)» — добавьте ему профиль «Робот ESEP». Пароль принят и сохранён.');
  } else {
    let n = -1;
    try { const b = JSON.parse(r.text); n = Array.isArray(b.value) ? b.value.length : -1; } catch { /* не JSON */ }
    if (n < 0) return fail('По адресу OData отвечает не 1С — проверьте адрес 1С.' + AGAIN);
    if (n === 0) warn.push('В 1С не выбран состав OData: Администрирование → Обслуживание → «Настройка автоматического REST-сервиса» (в старых версиях — «Настройка стандартного интерфейса OData») → «Состав».');
    else {
      // организации базы: фирма кода должна быть среди них (решение Жанны 11.12.2026 11:10); БИН всех организаций — в onec_cred.org_bins
      let o: { status: number; text: string } | null = null;
      try { o = await onecTryGet(t.base, t.login, pass, 'Catalog_%D0%9E%D1%80%D0%B3%D0%B0%D0%BD%D0%B8%D0%B7%D0%B0%D1%86%D0%B8%D0%B8?$format=json', true); } catch { /* сеть — без сверки */ }
      if (o && o.status !== 200) warn.push('Справочник «Организации» не открыт в OData (ответ ' + o.status + ') — откройте его в «Составе» OData.');
      if (o && o.status === 200) {
        try { orgs = orgBins(JSON.parse(o.text).value || []); } catch { /* не JSON */ }
        if (orgs && orgs.length) {
          const { data: eg } = await srv.rpc('onec_enroll_get', { p_hash: hash });
          const { data: co } = eg?.company_id ? await srv.from('companies').select('bin').eq('id', eg.company_id).maybeSingle() : { data: null };
          const b = binOf(co?.bin);
          if (/^\d{12}$/.test(b) && !orgs.includes(b)) {
            await srv.rpc('onec_cred_bins', { p_base: t.base, p_bins: orgs });
            return fail(wrongBaseText(b) + ' Подключение этой фирмы не засчитано.');
          }
        }
      }
      // константы дат запрета изменения (11.12.2026): «Диагностика поступлений и реализаций» выключает их через OData на время загрузки
      // и возвращает как было; без них робот фирму не начинает. Обработка с 11.12.2026 открывает их сама — замечание для старой и «вручную»
      try {
        const dz = await onecTryGet(t.base, t.login, pass, encodeURI('Constant_ИспользоватьДатыЗапретаИзменения') + '?$format=json', false);
        if (dz.status !== 200) warn.push('Константы дат запрета изменения не открыты в OData (ответ ' + dz.status + ') — без них «Диагностика поступлений и реализаций» не начнёт загрузку. Откройте в «Составе» OData константы «Использовать даты запрета изменения» и «Применять дату запрета для полных прав» или нажмите в кабинете ESEP «Подключить заново».');
      } catch { /* необязательная проверка */ }
    }
  }
  // права администратора «Робота» (решение Жанны 11.12.2026 — во всех базах). По OData их не проверить (нет надёжного признака, карточка
  // 2026-12-11-prava-robota-diagnostika) — права берутся из отчёта обработки (её список профилей), «вручную» — по инструкции (шаг 04).
  // «Проверить ещё раз» (info нет) — из сохранённого отчёта. Нет прав — замечание, не отказ: пароль уже стоит, терять его нельзя
  // (старая обработка «Администратор» не даёт). В кабинете — строка «без прав администратора» и «Подключить заново» (onec_cred.full_rights),
  // поэтому в «Что ещё сделать» (notes) не пишется — только в ответ обработке и кабинету.
  const si: any = info || (await srv.rpc('onec_enroll_info', { p_hash: hash })).data || null;
  let full: boolean | null = null, src = '';
  if (si && si.manual) { full = true; src = 'manual'; }
  else if (si && Array.isArray(si.profiles) && si.profiles.length) { full = si.profiles.includes('Администратор'); src = 'epf'; }
  const warnOnly: string[] = [];
  if (full !== true) warnOnly.push('У «Робота» нет прав администратора — «Диагностика поступлений и реализаций» не сможет работать. Дайте «Роботу» профиль «Администратор» или нажмите в кабинете ESEP «Подключить заново».');
  if (warn.length) await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'opened', p_error: null, p_info: { ...(si || {}), notes: [...((si && si.notes) || []), ...warn] } });
  const { data: d } = await srv.rpc('onec_enroll_finish', { p_hash: hash, p_ok: true, p_error: null });
  if (!d?.ok) return { ok: false, error: BAD_CODE };
  await srv.rpc('onec_cred_full', { p_base: t.base, p_full: full, p_src: src || null });
  if (orgs && orgs.length) await srv.rpc('onec_cred_bins', { p_base: t.base, p_bins: orgs });
  // профиль ИС ЭСФ «Робот» (11.12.2026): итог обработки по БИН; старая обработка и «вручную» — null («не проверен — Подключить заново»)
  await srv.rpc('onec_cred_esf', { p_base: t.base, p_esf: si && Array.isArray(si.esf) ? cleanEsf(si.esf) : null, p_hash: hash });
  if (cred) await srv.rpc('onec_cred_warn', { p_base: t.base, p_text: cred });
  // пароль стал рабочим — копия в хранилище ESEP (ошибка копии подключение не ломает: «⚠» в «Управление» → «Доступ к 1С»)
  await onecVaultCopy(String(t.base), String(t.login), pass);
  return { ok: true, warn: [...warn, ...warnOnly] };
}
