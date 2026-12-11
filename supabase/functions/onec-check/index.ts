// Проверка связи с облачной 1С фирмы через OData.
// Логин и пароль 1С — общий модуль _shared/onec_auth.ts: пароль «Робота» этой базы (private.onec_cred), пока его нет — общий ONEC_USER / ONEC_PASSWORD.
// Только https, переадресация — ошибка, пароль базы уходит только на её адрес.
// Вызов из кабинета: { company_id } — одна фирма (любой участник фирмы); { all: true } — все фирмы с адресом 1С (только администратор).
// { action: 'cred_set', company_id, login?, password } — только администратор ESEP: проверить пароль «Робота» на базе фирмы (ответ OData 200)
//   и сохранить его зашифрованным для этой базы (этап 1 — без кнопки в кабинете; пароль в ответ и в журнал не попадает).
// Результат пишется в companies.onec_check = { ok, code, message, detail?, objects?, at }.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { onecBase, onecFetch, onecOwn, onecCredPut, onecTry, onecLoginOk, WRONG_BASE } from '../_shared/onec_auth.ts';
import { binOf, orgBins, wrongBaseText } from '../_shared/onec_orgs.ts';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const TIMEOUT = 20000;

type Check = { ok: boolean; code: string; message: string; detail?: string; objects?: number; at: string };

// без логина и пароля: есть ли база по адресу
async function get(url: string) {
  const ctl = new AbortController();
  const t = setTimeout(() => ctl.abort(), TIMEOUT);
  try {
    const r = await fetch(url, { headers: { Accept: 'application/json' }, signal: ctl.signal, redirect: 'manual' });
    const text = await r.text().catch(() => '');
    return { status: r.status, text };
  } finally { clearTimeout(t); }
}

function snippet(t: string) {
  return t.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 200);
}

function netError(e: unknown): Check {
  const m = String((e as Error)?.message ?? e);
  const at = new Date().toISOString();
  if ((e as Error)?.name === 'AbortError') return { ok: false, code: 'timeout', message: '1С недоступна на сервере: сервер не ответил за 20 секунд', detail: m, at };
  if (/certificate|tls|ssl/i.test(m)) return { ok: false, code: 'tls', message: 'Сервер 1С отвечает, но его сертификат безопасности не принимается', detail: m, at };
  if (/dns|lookup|resolve|name or service/i.test(m)) return { ok: false, code: 'no_host', message: '1С недоступна: адрес сервера не найден — проверьте адрес 1С', detail: m, at };
  return { ok: false, code: 'unreachable', message: '1С недоступна на сервере: сервер не отвечает', detail: m, at };
}

async function check(url: string): Promise<Check> {
  const at = new Date().toISOString();
  let root: string, r;
  try { root = onecBase(url); r = await onecFetch(root, '?$format=json', { ms: TIMEOUT, base: true }); }   // по базе: корень OData, без данных (проверка связи — она же сверяет фирму с базой)
  catch (e) {
    const x = e as Error & { code?: string };
    if (x.name !== 'OnecError') return netError(e);
    // адрес не https, переадресация, пароль не задан или не расшифровывается — в 1С с паролем не ходили
    if (x.code === 'redirect') return { ok: false, code: 'redirect', message: 'Сервер перенаправляет запрос — проверьте адрес 1С (https, порт)', at };
    return { ok: false, code: x.code === 'not_https' || x.code === 'bad_url' ? x.code : x.code === 'no_secret' ? 'no_secret' : 'cred', message: x.message, at };
  }
  const s = r.status;
  if (s === 200) {
    let n = -1;
    try { const b = JSON.parse(r.text); n = Array.isArray(b.value) ? b.value.length : -1; } catch { /* не JSON */ }
    if (n === 0) return { ok: false, code: 'no_objects', message: 'OData включена, но в ней не выбран состав объектов («Настройка стандартного интерфейса OData»)', at };
    if (n < 0) return { ok: false, code: 'bad_answer', message: 'По адресу OData отвечает не 1С — проверьте адрес 1С', detail: snippet(r.text), at };
    return { ok: true, code: 'ok', message: 'Связь с 1С есть', objects: n, at };
  }
  if (s === 401) return { ok: false, code: 'auth', message: (await onecOwn(root)) ? '1С не пускает «Робота» с паролем этой базы' : 'Нет такого пользователя в 1С или неверный пароль', at };
  if (s === 403) return { ok: false, code: 'forbidden', message: 'У пользователя 1С нет прав на OData', detail: snippet(r.text), at };
  if (s >= 300 && s < 400) return { ok: false, code: 'redirect', message: 'Сервер перенаправляет запрос — проверьте адрес 1С (http/https, порт)', at };
  if (s === 502 || s === 503 || s === 504) return { ok: false, code: 'down', message: '1С недоступна на сервере: база выключена или на обслуживании', detail: 'HTTP ' + s, at };
  const txt = snippet(r.text);
  if (s === 500 && /лиценз|licen/i.test(r.text)) return { ok: false, code: 'license', message: 'В 1С закончились свободные лицензии', detail: txt, at };
  if (s === 500 && /(информационн\S* баз\S*|infobase).{0,40}(не найден|not found)/i.test(r.text)) return { ok: false, code: 'no_base', message: 'На сервере нет базы с таким адресом', detail: txt, at };
  if (s === 404 || s === 400 || s === 500) {
    // OData не отвечает — смотрим, есть ли сама база по этому адресу
    let b;
    try { b = await get(root + '/ru_RU/'); } catch (e) { return netError(e); }
    if (b.status === 404) return { ok: false, code: 'no_base', message: 'На сервере нет базы с таким адресом — проверьте адрес 1С', detail: 'OData: HTTP ' + s, at };
    return { ok: false, code: 'odata_off', message: 'База есть, но OData не включена в публикации 1С', detail: 'OData: HTTP ' + s + (txt ? ' · ' + txt : ''), at };
  }
  return { ok: false, code: 'http_' + s, message: '1С ответила ошибкой ' + s, detail: txt, at };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const sbSrv = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    const p = await req.json().catch(() => ({} as any));
    if (p.action === 'cred_set') {
      const { data: adm } = await sbUser.rpc('am_i_admin');
      if (!adm) return j({ ok: false, error: 'Только для администратора ESEP' }, 403);
      const { data: u } = await sbUser.auth.getUser();
      const id = String(p.company_id || ''), login = String(p.login || 'Робот').trim(), pass = String(p.password || '');
      if (!/^[0-9a-f-]{36}$/i.test(id) || !pass) return j({ ok: false, error: 'Не указаны фирма или пароль' }, 400);
      if (!onecLoginOk(login)) return j({ ok: false, error: 'Логин «Робота» пустой или содержит «:»' }, 400);
      const { data: f } = await sbSrv.from('companies').select('onec_url').eq('id', id).maybeSingle();
      if (!f || !f.onec_url) return j({ ok: false, error: 'В профиле фирмы не указан адрес 1С' });
      try {
        const st = await onecTry(f.onec_url, login, pass);   // сначала убедиться, что 1С пускает с этим паролем
        if (st !== 200) return j({ ok: false, error: st === 401 ? '1С не пускает «' + login + '» с этим паролем' : st >= 300 && st < 400 ? 'Сервер перенаправляет запрос — проверьте адрес 1С' : '1С ответила ошибкой ' + st });
        await onecCredPut(f.onec_url, login, pass, u?.user?.id || null);
        // пароль задал администратор ESEP через эту фирму — фирма подтверждена в этой базе (карточка 2026-12-11-parol-robota-po-firme)
        { const { error: ce } = await sbSrv.rpc('onec_firm_confirm', { p_company: id, p_on: true, p_by: u?.user?.id || null }); if (ce) console.log('onec-check onec_firm_confirm', ce.message.slice(0, 200)); }
        return j({ ok: true, base: onecBase(f.onec_url) });
      } catch (e) {
        const x = e as Error;
        return j({ ok: false, error: x.name === 'OnecError' ? x.message : x.name === 'AbortError' ? '1С не ответила за 20 секунд' : '1С недоступна: ' + x.message });
      }
    }
    let firms: { id: string; name: string; onec_url: string | null; bin?: string | null }[] = [];
    if (p.all) {
      const { data: adm } = await sbUser.rpc('am_i_admin');
      if (!adm) return j({ ok: false, error: 'Только для администратора ESEP' }, 403);
      const { data } = await sbSrv.from('companies').select('id,name,onec_url,bin').not('onec_url', 'is', null).order('name');
      firms = data || [];
    } else {
      const id = String(p.company_id || '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return j({ ok: false, error: 'Не указана фирма' }, 400);
      // RLS: фирму видит только её участник или администратор
      const { data } = await sbUser.from('companies').select('id,name,onec_url,bin').eq('id', id).maybeSingle();
      if (!data) return j({ ok: false, error: 'Фирма не найдена или нет доступа' }, 403);
      if (!data.onec_url) return j({ ok: false, error: 'В профиле фирмы не указан адрес 1С' });
      firms = [data];
    }
    const results: any[] = [];
    // организации базы — один раз на базу за вызов (в одной 1С несколько фирм — нормально; проверяем «БИН фирмы есть в базе»)
    const orgsOf = new Map<string, Promise<string[] | null>>();
    const orgsGet = (url: string) => {
      const b = onecBase(url);
      if (!orgsOf.has(b)) orgsOf.set(b, (async () => {
        try {
          const r = await onecFetch(b, encodeURI('Catalog_Организации') + '?$format=json', { ms: TIMEOUT, base: true });   // по базе: только организации — по ним и подтверждается фирма
          if (r.status !== 200) return null;
          const bins = orgBins(JSON.parse(r.text).value || []);
          if (bins.length) await sbSrv.rpc('onec_cred_bins', { p_base: b, p_bins: bins });
          return bins;
        } catch { return null; }   // не открыт в OData, сеть — без сверки
      })());
      return orgsOf.get(b)!;
    };
    for (let i = 0; i < firms.length; i += 5) {
      const part = firms.slice(i, i + 5);
      const res = await Promise.all(part.map(async (f) => {
        let c = await check(f.onec_url!);
        // связь есть — БИН фирмы должен быть среди организаций базы (решение Жанны 11.12.2026 11:10: чужой адрес базы у фирмы)
        if (c.ok) {
          const bins = await orgsGet(f.onec_url!), b = binOf(f.bin);
          if (bins && bins.length && /^\d{12}$/.test(b) && !bins.includes(b)) c = { ok: false, code: 'wrong_base', message: wrongBaseText(b), at: c.at };
          // у базы свой пароль, а фирма в ней не подтверждена (организации базы не прочитаны, сама не подключала, администратор не подтверждал) —
          // роботы по ней пароль не получат (карточка 2026-12-11-parol-robota-po-firme)
          if (c.ok) {
            const { data: st } = await sbSrv.rpc('onec_firm_states', { p_ids: [f.id] });
            if (((st || []) as any[])[0]?.state === 'unconfirmed') c = { ok: false, code: 'unconfirmed', message: WRONG_BASE, at: c.at };
          }
        }
        await sbSrv.from('companies').update({ onec_check: c }).eq('id', f.id);
        return { id: f.id, name: f.name, ...c };
      }));
      results.push(...res);
    }
    return j({ ok: true, results });
  } catch (e) {
    return j({ ok: false, error: String((e as Error).message ?? e) }, 200);
  }
});
