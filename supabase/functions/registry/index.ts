// Сверка реквизитов фирмы по БИН/ИИН с государственными источниками: КГД (X-Portal-Token) и портал «Открытые данные» data.egov.kz (apiKey).
// Секреты (кладёт Жанна): KGD_TOKEN, EGOV_KEY. Ключи наружу не выдаются.
// Пользователь кабинета: { company_id } — фирма должна быть ему доступна (RLS). Ответ: { ok, data } и запись в companies.registry / registry_at.
// Пользователь с правом «Оплата»: { payer: bin } — реквизиты плательщика для счёта (только название, адрес, ИП/ЮЛ, НДС; в базу не пишет).
// Сервер (x-server-key): { probe: true, bin, pay_kbk? } — сырой ответ источников для проверки.
// Условия data.egov.kz: не больше 40 запросов в минуту, данные не изменять, источник указывать. Всю базу не копируем — только поля своих фирм.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { unzipSync, strFromU8 } from 'npm:fflate@0.8.2';
import { addrShort } from '../_shared/addr.ts';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const adm = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const KGD_TOKEN = Deno.env.get('KGD_TOKEN') || '', EGOV_KEY = Deno.env.get('EGOV_KEY') || '';
const KGD = 'https://kgd.gov.kz/services/isnaportalsync/public', EGOV = 'https://data.egov.kz/api/v4';

async function call(url: string, init: RequestInit = {}, ms = 20000) {
  const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), ms);
  try {
    const r = await fetch(url, { ...init, signal: ctl.signal });
    const txt = await r.text(); let body: any = txt;
    try { body = JSON.parse(txt); } catch (_) { /* не JSON */ }
    return { status: r.status, body };
  } catch (e) { return { status: 0, body: null as any, error: String((e as Error).message ?? e) }; } finally { clearTimeout(t); }
}
const kgd = (path: string) => call(KGD + path, { headers: { 'X-Portal-Token': KGD_TOKEN, Accept: 'application/json' } });
// БИН юрлица: пятая цифра 4, 5 или 6; у ИИН на этом месте десятки дня рождения (0–3)
const isUL = (bin: string) => Number(bin[4]) >= 4;
const day = (v: unknown) => { const m = String(v || '').match(/^\d{4}-\d{2}-\d{2}/); return m ? m[0] : null; };
const title = (s: string) => s.toLowerCase().replace(/(^|[\s\-«"(])([a-zа-яёәғқңөұүһі])/g, (_m, a, b) => a + b.toUpperCase());
const sentence = (s: string) => { const t = s.trim().toLowerCase(); return t ? t[0].toUpperCase() + t.slice(1) : t; };

// реестр юрлиц (портал «Открытые данные»): адрес, основной ОКЭД (с кодом по справочнику), руководитель — дописывает в out
async function egovUL(bin: string, out: any) {
  if (!EGOV_KEY) out.errors.push('Не задан ключ портала «Открытые данные»');
  else {
    const src = encodeURIComponent(JSON.stringify({ size: 5, query: { bool: { must: [{ match: { bin } }] } } }));
    // портал бывает медленным: ждём до 45 с и при сбое пробуем ещё раз
    const gu = EGOV + '/gbd_ul/v1?apiKey=' + encodeURIComponent(EGOV_KEY) + '&source=' + src;
    let g = await call(gu, {}, 45000);
    if (g.status === 0 || g.status >= 500) { await new Promise((r) => setTimeout(r, 2000)); g = await call(gu, {}, 45000); }
    const row = Array.isArray(g.body) ? g.body.find((x: any) => String(x.bin) === bin) : null;
    if (g.status === 200 && row) {
      out.addr = String(row.addressru || '').replace(/,?\s*тел\.?\s*[:+\d(].*$/i, '').trim() || null;
      // полный адрес (addr) — как в реестре: идёт в «Реквизиты», счёт ESEP («Другой плательщик») и документы; короткий (addr_short) — только
      // для показа на карточке фирмы и сравнения с кабинетом налогоплательщика («РК, г. Шымкент, р-н …», _shared/addr.ts)
      out.addr_short = out.addr ? addrShort(out.addr) || null : null;
      out.oked = row.okedru ? sentence(String(row.okedru)) : null;
      // код ОКЭД по справочнику (public.oked): название сравниваем без регистра, пробелов и знаков («какойлибо» = «какой-либо»); берём, только если код один
      if (out.oked) { const nk = (t: string) => t.toLowerCase().replace(/ё/g, 'е').replace(/[^а-яa-z0-9]/g, ''); const want = nk(out.oked);
        const { data: all } = await adm.from('oked').select('code,name'); const hit = (all || []).filter((o: any) => nk(String(o.name)) === want);
        if (hit.length === 1) { out.oked_code = hit[0].code; out.oked = hit[0].name; }
        else if (!hit.length) { const near = (all || []).filter((o: any) => nk(String(o.name)).startsWith(want)); if (near.length) out.oked_near = near.slice(0, 5).map((o: any) => o.code + ' — ' + o.name); } }
      out.director = row.director ? title(String(row.director)) : null;
      out.status = row.statusru || null; out.name_reg = row.nameru || null;
      if (!out.reg_date) out.reg_date = day(row.datereg);
      out.sources.push('портал «Открытые данные» data.egov.kz');
    } else if (g.status === 200) out.errors.push('В реестре юридических лиц запись не найдена');
    else out.errors.push('Портал «Открытые данные» не ответил' + (g.status ? ' (ответ ' + g.status + ')' : ' вовремя') + ' — попробуйте сверить позже');
  }
}

async function check(bin: string) {
  const kind = isUL(bin) ? 'UL' : 'IP';
  const out: any = { bin, kind, at: new Date().toISOString(), errors: [] as string[], sources: [] as string[] };
  if (!KGD_TOKEN) out.errors.push('Не задан токен КГД');
  else {
    const [tp, nds, liq, snr] = await Promise.all([
      kgd('/taxpayer-data?taxpayerCode=' + bin + '&taxpayerType=' + kind),
      kgd('/search-payer-data?taxpayerCode=' + bin),
      kgd('/find-liquidated-taxpayer?taxpayerCode=' + bin + '&page=0&pageSize=5'),
      kgd('/snr-search/search?uin=' + bin),   // налоговый режим (ст. 716 НК, сведения с 01.01.2026)
    ]);
    const r = tp.body?.taxpayerPortalSearchResponses?.[0];
    if (tp.status === 200 && r && r.messageResult === 'SUCCESS') {
      const fn = r.name || (r.fullName && typeof r.fullName === 'object' ? [r.fullName.lastName, r.fullName.firstName, r.fullName.middleName].filter(Boolean).join(' ') : r.fullName);
      out.name = fn || null; out.reg_date = day(r.beginDate); out.end_date = day(r.endDate); out.end_reason = r.additionalInfo || r.endReasonCode || null; out.ugd = r.taxOrg || null;
      out.sources.push('КГД');
      // код УГД по платежам не определяем (решение Жанны 01.12.2026): источник — принятые отчёты в кабинете налогоплательщика (робот КН)
    } else out.errors.push('КГД, поиск налогоплательщика: ' + (r?.errorMessage || tp.error || 'ответ ' + tp.status));
    if (nds.status === 200) {
      const b = nds.body;
      if (b && typeof b === 'object' && b.ndsRegistrationDate) {
        const rs = b.ndsDeregistrationReason;
        out.vat = { payer: !b.ndsDeregistrationDate, date: day(b.ndsRegistrationDate), dereg: day(b.ndsDeregistrationDate), reason: rs && typeof rs === 'object' ? rs.ru || rs.code || null : rs || null };
      } else out.vat = { payer: false };
    } else out.errors.push('КГД, плательщик НДС: ' + (nds.error || 'ответ ' + nds.status));
    if (snr.status === 200 && snr.body?.status === 'SUCCESS' && Array.isArray(snr.body.stmList)) {
      const cur = snr.body.stmList.filter((x: any) => !x.endDate).sort((a: any, b: any) => String(b.beginDate).localeCompare(String(a.beginDate)))[0];
      if (cur) { const n = String(cur.typeNameRu || ''); const code = /упрощ/i.test(n) ? 'simplified' : /общеустановл/i.test(n) ? 'general' : /рознич/i.test(n) ? 'retail' : /самозанят/i.test(n) ? 'self_employed' : /крестьян|фермер/i.test(n) ? 'farm' : 'other';
        out.regime = { code, name: n, since: day(cur.beginDate), type: cur.type || null }; }
      out.regime_history = snr.body.stmList.map((x: any) => ({ name: x.typeNameRu || '', from: day(x.beginDate), to: day(x.endDate) }));
    } else if (snr.status !== 200) out.errors.push('КГД, налоговый режим: ' + (snr.error || 'ответ ' + snr.status));
    // ликвидация — только текущая: запись с датой окончания не позже сегодня (Алматы) — прошлое (ИП Билецкий: 05.03–06.03.2019, решение Жанны 08.12.2026)
    if (liq.status === 200) { const c0 = liq.body?.taxpayers?.content, td = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
      const c = Array.isArray(c0) ? c0.filter((x: any) => { const e = day(x?.endDate ?? x?.finishDate ?? x?.liquidationEndDate); return !e || e > td; }) : [];
      out.liquidation = c.length ? (day(c[0].beginDate) || 'да') : null; }
    else out.errors.push('КГД, ликвидация: ' + (liq.error || 'ответ ' + liq.status));
  }
  // адрес, вид деятельности и руководитель — только для юрлиц (в реестре Минюста ИП нет)
  if (kind === 'UL') await egovUL(bin, out);
  return out;
}

// раз в день (cron private.oked_daily_kick): основной ОКЭД ТОО из реестра против «Реквизитов» — только у фирм с подключённым
// «Контролем порога НДС» или «Контролем порога СНР» (public.oked_daily_firms). «Реквизиты» не меняем: при расхождении — задача
// пользователям фирмы подтвердить через «Сверить с госпорталами» (public.oked_change_task, повтор — только когда прежняя закрыта)
const okedN = (v: unknown) => String(v || '').replace(/\D/g, '');
async function okedDaily() {
  const { data: firms, error } = await adm.rpc('oked_daily_firms');
  if (error) return { ok: false, error: error.message };
  let checked = 0, tasks = 0; const errors: string[] = [];
  for (const f of (firms || []) as any[]) {
    const bin = okedN(f.bin); if (!/^\d{12}$/.test(bin) || !isUL(bin)) continue;
    const out: any = { bin, kind: 'UL', at: new Date().toISOString(), errors: [] as string[], sources: [] as string[] };
    await egovUL(bin, out); checked++;
    if (!out.oked_code) { if (out.errors.length) errors.push(f.name + ': ' + out.errors.join('; ')); }
    else {
      const o0 = (Array.isArray(f.requisites?.oked) ? f.requisites.oked : [])[0] || [], had = okedN(o0[0]);
      if (had !== out.oked_code) {
        const { data: t, error: e2 } = await adm.rpc('oked_change_task', { p_company: f.id, p_old: had ? had + (o0[1] ? ' — ' + o0[1] : '') : '', p_new: out.oked_code + ' — ' + out.oked, p_code: out.oked_code });
        if (e2) errors.push(f.name + ': ' + e2.message); else tasks += Number(t) || 0;
      }
    }
    await new Promise((r) => setTimeout(r, 1600));   // портал «Открытые данные»: не больше 40 запросов в минуту
  }
  return { ok: true, firms: (firms || []).length, checked, tasks, errors };
}

// платежи в бюджет из КГД после даты проверки ЛС по КБК с долгом (остатков ЛС без «Токена ЛС» КГД не отдаёт) — запись в public.ls_kgd
const kbkN = (v: unknown) => String(v || '').replace(/\D/g, '');
async function lsKgd(companyId: string, bin: string, sinceIn: unknown, kbksIn: unknown) {
  const since = day(sinceIn) || '1900-01-01', kbks = (Array.isArray(kbksIn) ? kbksIn : []).map(kbkN).filter(Boolean);
  const tp = await kgd('/taxpayer-data?taxpayerCode=' + bin + '&taxpayerType=' + (isUL(bin) ? 'UL' : 'IP'));
  let payments: any[] = [], error: string | null = null;
  if (tp.status !== 200) error = 'КГД не ответил' + (tp.status ? ' (' + tp.status + ')' : '');
  else {
    const pay = tp.body?.paymentAnswer?.payment;
    payments = (Array.isArray(pay) ? pay : []).filter((x: any) => String(day(x.receiptDate) || '') >= since && (!kbks.length || kbks.includes(kbkN(x.kbk))))
      .sort((a: any, b: any) => String(b.receiptDate).localeCompare(String(a.receiptDate))).slice(0, 30)
      .map((x: any) => ({ kbk: String(x.kbk), date: day(x.receiptDate), sum: Number(x.summa) || 0, pen: String(x.payType) === '2', ogd: x.taxOrgCode || '' }));
  }
  const row = { company_id: companyId, checked_at: new Date().toISOString(), since, payments, error };
  await adm.from('ls_kgd').upsert(row, { onConflict: 'company_id' });
  return row;
}

// справочник ОКЭД: официальный файл Бюро национальной статистики (НК РК 03-2019 с изм. 4) → таблица public.oked (код из 5 цифр, название)
const OKED_URL = 'https://stat.gov.kz/upload/iblock/68e/lki56d5rxyenji6uc8ciz8zjv80clauu/' + encodeURIComponent('ОКЭД с Изм 4_rus.docx');
async function okedLoad() {
  const r = await fetch(OKED_URL); if (!r.ok) return { ok: false, error: 'Файл ОКЭД не скачался: ' + r.status };
  const files = unzipSync(new Uint8Array(await r.arrayBuffer()), { filter: (f) => f.name === 'word/document.xml' });
  const xml = strFromU8(files['word/document.xml']);
  const seen = new Set<string>(), rows: { code: string; name: string }[] = [];
  for (const par of xml.split('</w:p>')) {
    const t = [...par.matchAll(/<w:t(?:\s[^>]*)?>([^<]*)<\/w:t>/g)].map((m) => m[1]).join('').replace(/&quot;/g, '"').replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/\s+/g, ' ').trim();
    const m = t.match(/^(\d{2})\.(\d{2})\.(\d)\s+(.+)$/);
    if (m && !seen.has(m[1] + m[2] + m[3])) { seen.add(m[1] + m[2] + m[3]); rows.push({ code: m[1] + m[2] + m[3], name: m[4].slice(0, 400) }); }
  }
  if (rows.length < 900) return { ok: false, error: 'В файле найдено мало кодов: ' + rows.length };
  const { error } = await adm.from('oked').upsert(rows, { onConflict: 'code' });
  return error ? { ok: false, error: error.message } : { ok: true, count: rows.length };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const p = await req.json().catch(() => ({} as any));
    const key = req.headers.get('x-server-key') || '';
    if (key) {
      const { data: ok } = await adm.rpc('server_robot_key_ok', { p_key: key });
      if (!ok) return j({ ok: false, error: 'Нет доступа' }, 403);
      if (p.oked_load) return j(await okedLoad());
      if (p.oked_daily) {   // отвечаем сразу, сверка идёт в фоне (результат — в журнале функции)
        // @ts-ignore EdgeRuntime есть в Supabase
        EdgeRuntime.waitUntil(okedDaily().then((r) => console.log('oked_daily', JSON.stringify(r))));
        return j({ ok: true, accepted: 'oked_daily' });
      }
      if (p.ls_kgd) {   // утренняя проверка платежей по долгам ЛС (private.ls_kgd_kick)
        const { data: c } = await adm.from('companies').select('id,bin').eq('id', String(p.ls_kgd)).maybeSingle();
        const b = String(c?.bin || '').replace(/\D/g, ''); if (!c || !/^\d{12}$/.test(b)) return j({ ok: false, error: 'Нет БИН/ИИН' });
        return j({ ok: true, ...(await lsKgd(c.id, b, p.since, p.kbks)) });
      }
      // разведка: сырой ответ одного сервиса КГД (только GET, только хост КГД) — чтобы найти, где лежат режим, приостановка и т.п.
      if (p.raw) { const path = String(p.raw); if (!/^\/[a-z0-9\-\/]+(\?[a-zA-Z0-9=&_\-]*)?$/.test(path)) return j({ ok: false, error: 'путь' }, 400);
        const base = p.base === 'open' ? 'https://kgd.gov.kz/services/isnaportalsync/open-api' : KGD; const r = await call(base + path, { headers: { 'X-Portal-Token': KGD_TOKEN, Accept: 'application/json' } });
        return j({ ok: true, status: r.status, body: typeof r.body === 'string' ? r.body.slice(0, 4000) : JSON.stringify(r.body).slice(0, 6000), error: r.error }); }
      const bin = String(p.bin || '').replace(/\D/g, '');
      if (!/^\d{12}$/.test(bin)) return j({ ok: false, error: 'БИН/ИИН — 12 цифр' }, 400);
      const res: any = { check: await check(bin) };
      if (p.pay_kbk) {   // последние платежи по одному КБК — для сверки с лицевым счётом
        const tp = await kgd('/taxpayer-data?taxpayerCode=' + bin + '&taxpayerType=' + (isUL(bin) ? 'UL' : 'IP'));
        const pay = tp.body?.paymentAnswer?.payment;
        res.payments = Array.isArray(pay) ? pay.filter((x: any) => String(x.kbk) === String(p.pay_kbk)).sort((a: any, b: any) => String(b.receiptDate).localeCompare(String(a.receiptDate))).slice(0, 8)
          .map((x: any) => ({ date: day(x.receiptDate), writeOff: day(x.writeOffDate), sum: x.summa, payType: x.payType, entryType: x.entryType, status: x.payStatus, ogd: x.taxOrgCode })) : (tp.body?.paymentAnswer || null);
      }
      return j({ ok: true, ...res });
    }
    const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const { data: me } = await sb.auth.getUser();
    if (!me?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
    // «Оплата» → «Другой плательщик»: название, адрес, ИП/ЮЛ, НДС по БИН/ИИН (оплата роботов, этап 2). Право «Оплата» хоть в одной фирме,
    // не больше 10 проверок в минуту и 50 в сутки на пользователя (data.egov.kz — 40 в минуту на всех). Ничего не пишет: плательщик сохраняется в payers только при выставлении счёта.
    if (p.payer) {
      const { data: can } = await sb.rpc('my_can_any', { p_action: 'pay' });
      if (!can) return j({ ok: false, error: 'Нет права оплачивать роботов' }, 403);
      const bin = String(p.payer).replace(/\D/g, '');
      if (!/^\d{12}$/.test(bin)) return j({ ok: false, error: 'БИН/ИИН — 12 цифр' }, 400);
      // лимит атомарно в базе: 10 проверок в минуту и 50 в сутки на пользователя
      const { data: hit, error: he } = await adm.rpc('pay_payer_hit', { p_user: me.user.id });
      if (he) return j({ ok: false, error: he.message });
      if (hit === 'minute') return j({ ok: false, error: 'Слишком часто — подождите минуту или впишите реквизиты вручную' }, 429);
      if (hit !== 'ok') return j({ ok: false, error: 'На сегодня проверок плательщика больше нельзя — впишите реквизиты вручную' }, 429);
      const d = await check(bin);
      const out = { bin, kind: d.kind, name: d.name || null, address: d.addr || null, vat_payer: d.vat ? !!d.vat.payer : null, errors: d.errors, sources: d.sources };
      return j({ ok: true, payer: out });
    }
    const { data: firm } = await sb.from('companies').select('id,bin').eq('id', String(p.company_id || '')).maybeSingle();
    if (!firm) return j({ ok: false, error: 'Фирма не найдена или нет доступа' }, 404);
    // «Обновить» у лицевых счетов: платежи в бюджет из КГД после даты проверки ЛС (по КБК с долгом) — видит любой участник фирмы
    if (p.ls_payments) {
      const bin = String(firm.bin || '').replace(/\D/g, ''); if (!/^\d{12}$/.test(bin)) return j({ ok: false, error: 'Нет БИН/ИИН' });
      const row = await lsKgd(firm.id, bin, p.since, p.kbks);
      return row.error ? j({ ok: false, error: row.error }) : j({ ok: true, at: row.checked_at, payments: row.payments });
    }
    // сверять (и записывать данные сверки) могут те, кто меняет реквизиты: владелец, главный бухгалтер, сопровождение
    const { data: mem } = await adm.from('memberships').select('role').eq('company_id', firm.id).eq('user_id', me.user.id).maybeSingle();
    if (!mem || !['owner', 'chief_accountant', 'service'].includes(String(mem.role))) return j({ ok: false, error: 'Сверять реквизиты могут владелец, главный бухгалтер и сопровождение' }, 403);
    const bin = String(firm.bin || '').replace(/\D/g, '');
    if (!/^\d{12}$/.test(bin)) return j({ ok: false, error: 'В профиле фирмы не указан БИН/ИИН из 12 цифр' });
    const data = await check(bin);
    if (data.sources.length) await adm.from('companies').update({ registry: data, registry_at: data.at }).eq('id', firm.id);
    return j({ ok: true, data });
  } catch (err) {
    return j({ ok: false, error: String((err as Error).message ?? err) });
  }
});
