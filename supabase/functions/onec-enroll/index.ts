// Подключение роботов ESEP к 1С «в один клик» (этап 2 карточки docs/tasks/2026-12-09-parol-robota-1c.md, решения Жанны 09.12.2026).
// Кабинет выдаёт одноразовый код → обработка «Подключение ESEP» (ops/1c/esep-connect) в 1С клиента по коду получает пароль «Робота»,
// ставит его сама и сообщает «готово» → сервер проверяет OData новым паролем и только тогда сохраняет пароль базы (private.onec_cred, ok).
// Пароль генерирует сервер; его не видит никто из людей. В ответах — только в одном ответе claim (обработке), в логи и журналы не пишется.
//
// Действия:
//   start  { company_id }                 — кабинет, вход обязателен; владелец/главбух/сопровождение фирмы (req_edit) или администратор ESEP.
//                                           Ответ: код (30 минут), ссылка esep1c://connect/<база>?c=<код> для помощника.
//   report { code, step, text?, info? }   — обработка: 'opened' (открылась), 'not_admin' (вошёл не администратор), 'error'.
//   claim  { code, conn }                 — обработка: conn = СтрокаСоединенияИнформационнойБазы(); база должна совпасть с базой кода.
//                                           Один раз. Ответ: логин и новый пароль.
//   finish { code, ok?, text?, info? }    — обработка: пароль поставлен (ok) или нет (text). Сервер сам идёт в OData новым паролем.
//   claim_manual { code }                 — запасной путь «вручную»: кабинет (вход, req_edit) показывает пароль один раз, пользователь вводит его в 1С;
//                                           потом кабинет вызывает finish тем же кодом.
// Ошибки по коду одинаковые («код не подходит или устарел») — не раскрывают, есть ли такой код.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { onecBase, onecGenPassword, onecSeal, onecOpen, onecTryGet, onecHostPublic } from '../_shared/onec_auth.ts';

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
  return { removed: arr(x.removed), profiles: arr(x.profiles), notes: arr(x.notes), user: clip(x.user, 20), platform: clip(x.platform, 40) };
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
      if (!f || !f.onec_url) return j({ ok: false, error: 'Сначала укажите адрес облачной 1С и сохраните карточку фирмы' });
      let base: string;
      try { base = onecBase(f.onec_url); await onecHostPublic(base); } catch (e) { return j({ ok: false, error: (e as Error).message }); }
      const code = newCode();
      const { data: r, error } = await srv.rpc('onec_enroll_start', { p_company: id, p_user: u.user.id, p_hash: await sha(code), p_base: base });
      if (error) return j({ ok: false, error: 'Не удалось начать подключение: ' + error.message });
      if (!r?.ok) return j({ ok: false, error: r?.error || 'Не удалось начать подключение' });
      const addr = base.slice('https://'.length);
      return j({ ok: true, code, expires_at: r.expires_at, base, link: HELPER_RE.test(addr) ? 'esep1c://connect/' + addr + '?c=' + code : null });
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
      return j({ ok: true, login: LOGIN, password: pass });
    }

    if (action === 'report') {
      const step = String(p.step || '');
      if (!['opened', 'not_admin', 'error'].includes(step)) return j({ ok: false, error: 'Неизвестный шаг' }, 400);
      const { data } = await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: step, p_error: clip(p.text, 500) || null, p_info: cleanInfo(p.info) });
      return j({ ok: !!data?.ok, ...(data?.ok ? {} : { error: BAD_CODE }) });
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
      const pass = newPassword();
      const s = await onecSeal(e.base, LOGIN, pass);
      const { data: c } = await srv.rpc('onec_enroll_claim', { p_hash: hash, p_base: e.base, p_login: LOGIN, p_ct: s.ct, p_iv: s.iv, p_kid: s.kid });
      if (!c?.ok) return j({ ok: false, error: BAD_CODE });
      return j({ ok: true, login: LOGIN, password: pass });
    }

    if (action === 'finish') {
      const info = cleanInfo(p.info);
      if (info) await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'opened', p_error: null, p_info: info });   // шаг не меняется, сохраняется отчёт обработки
      if (p.ok === false) {
        const { data } = await srv.rpc('onec_enroll_finish', { p_hash: hash, p_ok: false, p_error: clip(p.text, 500) || 'Обработка не смогла поставить пароль' });
        return j({ ok: !!data?.ok, ...(data?.ok ? {} : { error: BAD_CODE }) });
      }
      const { data: t } = await srv.rpc('onec_enroll_tmp', { p_hash: hash });
      if (!t || !t.ct) return j({ ok: false, error: BAD_CODE });
      const fail = async (text: string) => { await srv.rpc('onec_enroll_finish', { p_hash: hash, p_ok: false, p_error: text }); return j({ ok: false, error: text }); };
      let pass: string;
      try { pass = await onecOpen(t.base, t.login, { ct: t.ct, iv: t.iv, kid: t.kid }); } catch (x) { return fail((x as Error).message); }
      let r;
      try { r = await onecTryGet(t.base, t.login, pass, '?$format=json'); }
      catch (x) { const e = x as Error; return fail(e.name === 'OnecError' ? e.message : e.name === 'AbortError' ? '1С не ответила серверу ESEP за 20 секунд — нажмите «Проверить ещё раз»' : '1С недоступна с сервера ESEP: ' + clip(e.message, 200)); }
      if (r.status === 401) return fail('1С не приняла новый пароль «Робота» — нажмите «Проверить ещё раз»; если повторится, напишите в ESEP');
      if (r.status === 403) return fail('У «Робота» нет права «Удаленный доступ (OData)» — проверьте профиль «Робот ESEP»');
      if (r.status >= 300 && r.status < 400) return fail('Сервер 1С перенаправляет запрос — проверьте адрес 1С в карточке фирмы');
      if (r.status !== 200) return fail('OData 1С ответила ошибкой ' + r.status + ' — проверьте, что в публикации базы включена OData');
      // пароль принят — сохраняем его, даже если состав OData ещё не выбран (иначе новый пароль потеряется)
      const warn: string[] = [];
      let n = -1;
      try { const b = JSON.parse(r.text); n = Array.isArray(b.value) ? b.value.length : -1; } catch { /* не JSON */ }
      if (n < 0) return fail('По адресу OData отвечает не 1С — проверьте адрес 1С');
      if (n === 0) warn.push('В 1С не выбран состав OData: Администрирование → Обслуживание → «Настройка автоматического REST-сервиса» (в старых версиях — «Настройка стандартного интерфейса OData») → «Состав».');
      else {
        try {
          const o = await onecTryGet(t.base, t.login, pass, 'Catalog_%D0%9E%D1%80%D0%B3%D0%B0%D0%BD%D0%B8%D0%B7%D0%B0%D1%86%D0%B8%D0%B8?$top=1&$select=Ref_Key&$format=json', false);
          if (o.status !== 200) warn.push('Справочник «Организации» не открыт в OData (ответ ' + o.status + ') — откройте его в «Составе» OData.');
        } catch { /* необязательная проверка */ }
      }
      if (warn.length) await srv.rpc('onec_enroll_report', { p_hash: hash, p_step: 'opened', p_error: null, p_info: { ...(info || {}), notes: warn } });
      const { data: d } = await srv.rpc('onec_enroll_finish', { p_hash: hash, p_ok: true, p_error: null });
      if (!d?.ok) return j({ ok: false, error: BAD_CODE });
      return j({ ok: true, warn });
    }

    return j({ ok: false, error: 'Неизвестное действие' }, 400);
  } catch (e) {
    return j({ ok: false, error: 'Ошибка сервера ESEP: ' + clip((e as Error).message, 200) });
  }
});
