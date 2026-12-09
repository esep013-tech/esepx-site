// Telegram из кабинета ESEP через бота (Bot API — бесплатно). Секрет: TELEGRAM_BOT_TOKEN.
// Пользователь (Authorization: его вход в кабинет):
//   test                          — тестовое сообщение себе (проверка Chat ID);
//   {target, action?: 'digest', kind?} — своему получателю: тестовое сообщение или сводка прямо сейчас;
//   event {event_id, pdf?, name?} — отчёт себе: короткое сообщение + PDF (pdf — base64, до 15 МБ).
// Сервер (x-server-key, триггер на новое сообщение робота): {event_id} — получателям из notify_targets («Профиль → Получатели уведомлений»):
//   у кого эта фирма входит в получателя, робот доступен и выбрано «сразу» (или «важное сразу», а сообщение критичное) — notify_event_targets.
// Сервер (расписание раз в 10 минут): {digest: <id получателя>, kind: 'morning'|'evening'} — сводка: утром что требует внимания, вечером что сделано за день.
// Сервер: {admin_text, link?} — служебное сообщение администраторам ESEP (у кого в профиле указан Chat ID): без названий фирм и людей (_shared/tg_admin.ts).
// Согласие (решение Жанны 04.12.2026): клиенту в Telegram — только при согласии на трансграничную передачу (public.tg_consents) по фирме сообщения
//   и при включённом private.settings tg_clients; служебное администратору — при tg_admin. Получателей по согласию отбирает база (notify_target_firms).
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { serverSetting } from '../_shared/llm.ts';
import { SITE, tgAdminSend } from '../_shared/tg_admin.ts';   // SITE — по окружению (тест → test.esepx.kz)

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const TOKEN = Deno.env.get('TELEGRAM_BOT_TOKEN') || '';
const adm = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const esc = (t: string) => String(t ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const NEED_CONSENT = 'Отправка в Telegram — только с вашего согласия: «Профиль» → «Уведомления в Telegram» → отметьте согласие и сохраните.';
// можно ли слать пользователю (по фирме или вообще): Telegram клиентам включён и есть согласие
const userOk = async (uid: string, company: string | null) => { const { data } = await adm.rpc('tg_user_ok', { p_user: uid, p_company: company }); return data === true; };

function tgError(d: any) {
  const m = String(d?.description || '');
  if (/chat not found/i.test(m)) return 'Telegram не нашёл этот Chat ID. Проверьте число и нажмите «Старт» у бота ESEP в Telegram.';
  if (/bot was blocked/i.test(m)) return 'Бот ESEP заблокирован в вашем Telegram — разблокируйте его и попробуйте ещё раз.';
  if (/unauthorized/i.test(m)) return 'Токен бота не подходит — проверьте секрет TELEGRAM_BOT_TOKEN.';
  return 'Telegram ответил ошибкой: ' + (m || 'неизвестно');
}
async function sendText(chat: string, text: string) {
  const r = await fetch(`https://api.telegram.org/bot${TOKEN}/sendMessage`, { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ chat_id: chat, text, parse_mode: 'HTML', disable_web_page_preview: true }) });
  const d = await r.json().catch(() => ({}));
  if (!d.ok) throw new Error(tgError(d));
}
async function sendDoc(chat: string, bytes: Uint8Array, name: string, caption: string) {
  const fd = new FormData();
  fd.append('chat_id', chat); fd.append('caption', caption); fd.append('parse_mode', 'HTML');
  fd.append('document', new Blob([bytes], { type: 'application/pdf' }), name);
  const r = await fetch(`https://api.telegram.org/bot${TOKEN}/sendDocument`, { method: 'POST', body: fd });
  const d = await r.json().catch(() => ({}));
  if (!d.ok) throw new Error(tgError(d));
}
// короткое сообщение об отчёте: фирма, заголовок, начало текста, ссылка в кабинет — на само сообщение (#f-<id>/ev/<id>, 09.12.2026)
function shortText(firm: any, ev: any, max = 900) {
  let body = String(ev.body || '').replace(/\r/g, '').trim();
  if (body.length > max) body = body.slice(0, max).replace(/\s+\S*$/, '') + '…';
  return '🏢 <b>' + esc(firm?.name || '') + '</b>\n' + esc(ev.title || '') + (body ? '\n\n' + esc(body) : '') + '\n\n<a href="' + SITE + '#f-' + ev.company_id + (ev.id ? '/ev/' + ev.id : '') + '">Открыть в кабинете ESEP</a>';
}

// подробности отчёта прямо в сообщении — чтобы не заходить в кабинет: кто именно, какой КБК и ОГД, какое уведомление и от какого числа
const dmy = (iso: string) => /^\d{4}-\d{2}-\d{2}/.test(iso || '') ? iso.slice(8, 10) + '.' + iso.slice(5, 7) + '.' + iso.slice(0, 4) : String(iso || '');
const sum2 = (v: number) => Math.abs(v).toLocaleString('ru-RU', { minimumFractionDigits: 2, maximumFractionDigits: 2 }) + ' ₸';
// длинный регистрационный номер ЭСФ в сообщении не нужен: берём короткий номер из скобок, иначе только дату
const nshort = (n: any) => { const t = String(n || '').trim(); if (t.length <= 20) return t; const m = t.match(/\(([^)]+)\)\s*$/); return m ? m[1] : ''; };
function detailLines(ev: any): string[] {
  const d = ev.details || {}; const L: string[] = [];
  if (d.kind === 'diag') {
    // коротко (решение Жанны 24.11.2026): до 3 документов — номерами, больше — только главные контрагенты; всё остальное — в кабинете
    const who = (list: any[], total: number) => {
      const by = new Map<string, number>();
      list.forEach((i: any) => { const n = String(i.contractor || 'Без контрагента'); by.set(n, (by.get(n) || 0) + 1); });
      const arr = [...by.entries()].sort((a, b) => b[1] - a[1]), full = list.length >= total;
      return arr.slice(0, 3).map(([n, k]) => esc(n) + (full && arr.length > 1 ? ' (' + k + ')' : '')).join(', ') + (arr.length > 3 || !full ? ' и др.' : '');
    };
    for (const c of d.checks || []) {
      if (!c.count) continue;
      const items = (c.items || []).slice().sort((a: any, b: any) => String(a.date || '').localeCompare(String(b.date || '')));
      if (c.count <= 3) {
        L.push('✍️ <b>' + esc(c.title) + ': ' + c.count + '</b>');
        items.forEach((x: any) => L.push('   • ' + esc(x.contractor || 'Без контрагента') + ' — ' + (nshort(x.number) ? '№ ' + esc(nshort(x.number)) + ' ' : '') + (x.date ? 'от ' + dmy(x.date) : '')));
      } else L.push('✍️ <b>' + esc(c.title) + ': ' + c.count + '</b>' + (items[0] && items[0].date ? ', с ' + dmy(items[0].date) : '') + '\n   ' + who(items, c.count));
    }
    const items = (d.esf && d.esf.items) || [], today = String(d.date || '');
    const grp = (title: string, list: any[], word: string, word1: string) => {
      if (!list.length) return;
      if (list.length <= 3) { L.push(title + ': ' + list.length + '</b>'); list.forEach((x: any) => L.push('   • ' + esc(x.contractor || 'Без контрагента') + ' — ' + esc(x.type || 'документ') + ' № ' + esc(x.number || '') + ', ' + word1 + ' ' + dmy(x.deadline))); }
      else L.push(title + ': ' + list.length + '</b>, ' + word + ' ' + dmy(list[0].deadline) + '\n   ' + who(list, list.length));
    };
    grp('⏰ <b>Просрочено ЭСФ', items.filter((x: any) => String(x.deadline) < today), 'самый ранний срок', 'срок был');
    grp('📤 <b>Отправить ЭСФ', items.filter((x: any) => String(x.deadline) >= today), 'ближайший срок', 'срок до');
  } else if (d.kind === 'ls_balances') {
    for (const r of d.rows || []) {
      const parts: string[] = [];
      ([['tax', 'налог'], ['pen', 'пеня'], ['fine', 'штраф'], ['pct', 'проценты']] as [string, string][]).forEach(([k, w]) => { const v = Number(r[k]) || 0; if (v < 0) parts.push(w + ' ' + sum2(v)); });
      if (parts.length) L.push('• <b>КБК ' + esc(r.kbk || '') + '</b> ' + esc(r.name || '') + (r.ogd ? ' · ОГД ' + esc(r.ogd) : '') + ': долг — ' + parts.join('; '));
    }
  } else if (d.kind === 'kn_check') {
    for (const i of d.items || []) {
      const st = String(i.status || ''), due = String(i.due || '');
      L.push('• ' + esc(i.title || '') + (i.delivered ? ' — от ' + esc(i.delivered) : '') + (st && st !== 'новые' ? ' · ' + esc(st) : '') + (due && due !== '—' ? ' · срок ' + esc(due) : ''));
    }
  }
  return L;
}
function notifyText(firm: any, ev: any) {
  const head = '🏢 <b>' + esc(firm?.name || '') + '</b>\n' + esc(ev.title || '');
  const tail = '\n\n<a href="' + SITE + '#f-' + ev.company_id + (ev.id ? '/ev/' + ev.id : '') + '">Открыть в кабинете ESEP</a>';
  const det = detailLines(ev);
  if (!det.length) return shortText(firm, ev, 600);
  // у диагностики текст отчёта повторяет подробности — берём подробности; у остальных — короткий итог и расшифровку
  let body = (ev.details && ev.details.kind === 'diag') ? '' : String(ev.body || '').replace(/\r/g, '').trim();
  if (body.length > 400) body = body.slice(0, 400).replace(/\s+\S*$/, '') + '…';
  let out = head + (body ? '\n\n' + esc(body) : '') + '\n';
  const lim = (ev.details && ev.details.kind === 'diag') ? 1800 : 3800;
  for (let k = 0; k < det.length; k++) {
    if (out.length + det[k].length + tail.length > lim) { out += '\n… полностью — в кабинете'; break; }
    out += '\n' + det[k];
  }
  return out + tail;
}

// ---- сводка: текст по данным notify_digest_data; пустую сводку не шлём
const plural = (n: number, a: string, b: string, c: string) => { const m = n % 100, k = n % 10; return m > 10 && m < 20 ? c : k === 1 ? a : k > 1 && k < 5 ? b : c; };
function digestText(d: any): string {
  const L: string[] = [], open: any[] = d.open || [], total = open.reduce((t, x) => t + (x.n || 0), 0), crit = open.reduce((t, x) => t + (x.crit || 0), 0);
  const day = dmy(String(d.date || ''));
  if (d.kind === 'morning') {
    const eds: any[] = d.eds || [], edsId = new Set(eds.map((x) => String(x.company_id || ''))), edsN = new Set(eds.map((x) => String(x.name || '')));
    // ЭЦП — по фирме одна запись (решение Жанны 09.12.2026): фирма есть в блоке «ЭЦП» — задача «Продление ключей ЭЦП» (вид eds) по ней в «к сроку» не повторяется.
    // Сверка по виду задачи и id фирмы (notify_digest_data, 20261209_ecp_svodka_eds.sql); в старых данных без kind / company_id — по названию и имени фирмы
    const edsDup = (x: any) => (x.kind ? x.kind === 'eds' : x.title === 'Продление ключей ЭЦП') && (x.company_id ? edsId.has(String(x.company_id)) : edsN.has(String(x.name || '')));
    // названия — как в кабинете (09.12.2026): задача о сроке ключа — «Ключи ЭЦП: заканчивается срок — продлить»
    const EDS_T = 'Ключи ЭЦП: заканчивается срок — продлить';
    const due: any[] = (d.due || []).filter((x: any) => !edsDup(x)).map((x: any) => (x.kind ? x.kind === 'eds' : x.title === 'Продление ключей ЭЦП') ? { ...x, title: EDS_T } : x), tasks: any[] = d.tasks || [];
    if (!total && !due.length && !tasks.length && !eds.length) return '';
    L.push('☀️ <b>Утренняя сводка ESEP · ' + day + '</b>');
    // отчётность: одинаковая форма с одним сроком — одной строкой со списком фирм; сначала просроченное
    if (due.length) {
      const g = new Map<string, { title: string; due: string; names: string[] }>();
      due.forEach((x) => { const k = (x.title || '') + '|' + (x.due || ''); if (!g.has(k)) g.set(k, { title: String(x.title || ''), due: String(x.due || ''), names: [] }); if (x.name) g.get(k)!.names.push(String(x.name)); });
      const arr = [...g.values()].sort((p, q) => p.due.localeCompare(q.due) || p.title.localeCompare(q.title));
      const over = arr.filter((x) => x.due < String(d.date)), soon = arr.filter((x) => x.due >= String(d.date));
      const line = (x: any) => '• ' + esc(x.title) + ' · ' + (x.due < String(d.date) ? 'срок был ' : 'срок ') + dmy(x.due) + (x.names.length ? ' — ' + (x.names.length > 6 ? x.names.slice(0, 6).map(esc).join(', ') + ' и ещё ' + (x.names.length - 6) : x.names.map(esc).join(', ')) : '');
      if (over.length) { L.push('', '❗ <b>Отчётность просрочена: ' + over.reduce((t, x) => t + Math.max(1, x.names.length), 0) + '</b>'); over.slice(0, 10).forEach((x) => L.push(line(x))); }
      if (soon.length) { L.push('', '📅 <b>Отчётность скоро: ' + soon.reduce((t, x) => t + Math.max(1, x.names.length), 0) + '</b>'); soon.slice(0, 10).forEach((x) => L.push(line(x))); }
    }
    if (tasks.length) {
      L.push('', '✅ <b>Мои задачи на сегодня и просроченные: ' + tasks.length + '</b>');
      // due — крайний срок задачи (позднее из «Срока» и «Крайнего срока», notify_digest_data); просрочка — по нему (09.12.2026)
      tasks.slice(0, 10).forEach((x) => L.push('• ' + esc(x.title || '') + (x.due ? ' · до ' + dmy(String(x.due)) + (x.time ? ' ' + esc(String(x.time)) : '') + (String(x.due) < String(d.date) ? ' ❗ просрочено' : '') : ' · без срока')));
      if (tasks.length > 10) L.push('… и ещё ' + (tasks.length - 10));
    }
    // err — новый ключ не принят компьютером ESEP: «не принят — загрузите заново» с причиной (срок — прежнего ключа, если есть); загруженный и ждущий приёма ключ
    // сюда не попадает (notify_digest_data → private.digest_eds, срок по private.ecp_eds_due)
    // два блока, как задачи кабинета: не принят — «Ключи ЭЦП: загрузить», срок — «Ключи ЭЦП: заканчивается срок — продлить»
    const edsE = eds.filter((x) => x.err), edsS = eds.filter((x) => !x.err);
    if (edsE.length) { L.push('', '🔑 <b>Ключи ЭЦП: загрузить</b>'); edsE.slice(0, 10).forEach((x) => L.push('• ' + esc(x.name || '') + ' — '
      + 'ключ ЭЦП не принят — загрузите заново (' + esc(String(x.err)) + ')' + (x.until ? ', прежний ' + (String(x.until) < String(d.date) ? 'истёк ' : 'до ') + dmy(String(x.until)) : ''))); }
    if (edsS.length) { L.push('', '🔑 <b>' + EDS_T + '</b>'); edsS.slice(0, 10).forEach((x) => L.push('• ' + esc(x.name || '') + ' — '
      + 'до ' + dmy(String(x.until || '')) + (String(x.until) < String(d.date) ? ' ❗ истекла' : ''))); }
    if (total) {
      L.push('', '🤖 <b>Не отработано в отчётах роботов: ' + total + (crit ? ' (важных ' + crit + ')' : '') + '</b>');
      const br: any[] = d.by_robot || [];
      if (br.length) {
        // по роботам: «Kaspi → 1С — 21: MM Export (12), MANARA PLUS (9)»; важное — с коротким заголовком
        const g = new Map<string, any[]>();
        br.forEach((x) => { const k = String(x.robot || 'Другое'); if (!g.has(k)) g.set(k, []); g.get(k)!.push(x); });
        const arr = [...g.entries()].map(([robot, fs]) => ({ robot, fs, n: fs.reduce((t, x) => t + (x.n || 0), 0), crit: fs.reduce((t, x) => t + (x.crit || 0), 0) }))
          .sort((p, q) => q.crit - p.crit || q.n - p.n);
        arr.forEach((r) => {
          const link = (x: any) => '<a href="' + SITE + '#f-' + x.id + '/feed">' + esc(x.name || '') + '</a>' + (x.crit ? ' ❗ ' + esc(String(x.title || '').slice(0, 60)) : x.n > 1 ? ' (' + x.n + ')' : '');
          L.push((r.crit ? '❗ ' : '• ') + '<b>' + esc(r.robot) + '</b> — ' + r.n + ': ' + r.fs.slice(0, 8).map(link).join(', ') + (r.fs.length > 8 ? ' и ещё ' + (r.fs.length - 8) + ' ' + plural(r.fs.length - 8, 'фирма', 'фирмы', 'фирм') : ''));
        });
      } else {
        open.slice(0, 12).forEach((x) => L.push((x.crit ? '❗ ' : '• ') + '<a href="' + SITE + '#f-' + x.id + '/feed">' + esc(x.name || '') + '</a> — ' + x.n + (x.crit ? ', важных ' + x.crit : '') + ': ' + (x.titles || []).map((t: string) => esc(String(t).slice(0, 70))).join('; ')));
        if (open.length > 12) L.push('… и ещё ' + (open.length - 12) + ' ' + plural(open.length - 12, 'фирма', 'фирмы', 'фирм'));
      }
    }
  } else {
    const robots: any[] = d.robots || [], people: any[] = d.people || [], done: any[] = d.tasks_done || [], errs = Number(d.run_errors) || 0;
    if (!robots.length && !people.length && !done.length && !errs) return '';
    L.push('🌙 <b>Вечерняя сводка ESEP · ' + day + '</b>');
    if (robots.length || errs) {
      L.push('', '🤖 <b>Роботы сегодня</b>');
      robots.forEach((x) => L.push('• ' + esc(x.name || '') + ' — ' + x.firms + ' ' + plural(x.firms, 'фирма', 'фирмы', 'фирм') + (x.attn ? ', требуют внимания: ' + x.attn : ', замечаний нет')));
      if (errs) L.push('❗ Запусков с ошибкой: ' + errs);
    }
    if (people.length) {
      L.push('', '👤 <b>Кто что сделал</b>');
      people.forEach((x) => { const p: string[] = [];
        if (x.marks) p.push('отработано пунктов: ' + x.marks); if (x.done) p.push('закрыто отчётов: ' + x.done); if (x.runs) p.push('запусков роботов: ' + x.runs); if (x.seen) p.push('просмотрено: ' + x.seen);
        L.push('• ' + esc(x.name || '') + ' — ' + p.join(', ')); });
    }
    if (done.length) { L.push('', '✅ <b>Закрыто задач: ' + done.length + '</b>'); done.slice(0, 10).forEach((x) => L.push('• ' + esc(x.title || ''))); if (done.length > 10) L.push('… и ещё ' + (done.length - 10)); }
    L.push('', total ? '📌 Осталось не отработано в отчётах роботов: ' + total + (crit ? ' (важных ' + crit + ')' : '') : '📌 В отчётах роботов всё отработано');
  }
  let out = '';
  for (const s of L) { if (out.length + s.length > 3700) { out += '\n… полностью — в кабинете'; break; } out += (out ? '\n' : '') + s; }
  return out + '\n\n<a href="' + SITE + '">Открыть кабинет ESEP</a>';
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const p = await req.json().catch(() => ({} as any));
    if (!TOKEN) return j({ ok: false, need_setup: true, error: 'Бот Telegram ещё не подключён к кабинету (нет секрета TELEGRAM_BOT_TOKEN).' });

    // ---- сервер: уведомление о новом сообщении робота
    const skey = req.headers.get('x-server-key') || '';
    if (skey) {
      const { data: ok } = await adm.rpc('server_robot_key_ok', { p_key: skey });
      if (!ok) return j({ ok: false, error: 'Нет доступа' }, 401);
      // служебное сообщение администраторам ESEP
      if (p.admin_text) {
        const r = await tgAdminSend(adm, String(p.admin_text), String(p.link || 'admin'));
        return j({ ok: true, sent: r.sent, errors: r.errors, off: r.off || undefined });
      }
      // клиентам Telegram выключен — ничего не шлём
      if ((await serverSetting(adm, 'tg_clients', 'true')).toLowerCase() === 'false') return j({ ok: true, sent: 0, off: true });
      // сводка получателю
      if (p.digest) {
        const { data: tt } = await adm.from('notify_targets').select('owner_id').eq('id', String(p.digest)).maybeSingle();
        if (!tt || !(await userOk(tt.owner_id, null))) return j({ ok: true, sent: 0, no_consent: true });
        const { data: d, error: de } = await adm.rpc('notify_digest_data', { p_target: String(p.digest), p_kind: p.kind === 'evening' ? 'evening' : 'morning' });
        if (de) return j({ ok: false, error: de.message });
        const text = d ? digestText(d) : '';
        if (!text) return j({ ok: true, sent: 0 });
        try { await sendText(String(d.address), text); return j({ ok: true, sent: 1 }); } catch (e) { return j({ ok: false, error: (e as Error).message }); }
      }
      const { data: ev } = await adm.from('events').select('id,company_id,robot_id,title,body,status,details').eq('id', String(p.event_id || '')).maybeSingle();
      if (!ev || ev.status !== 'new') return j({ ok: true, sent: 0 });
      const { data: firm } = await adm.from('companies').select('name').eq('id', ev.company_id).maybeSingle();
      // куда слать — решает база по списку получателей; один чат — одно сообщение
      const { data: tg } = await adm.rpc('notify_event_targets', { p_event: ev.id });
      const chats = new Set<string>((Array.isArray(tg) ? tg : []).map((c: any) => String(c || '').trim()).filter(Boolean));
      let sent = 0; const errs: string[] = [];
      for (const c of chats) { try { await sendText(c, notifyText(firm, ev)); sent++; } catch (e) { errs.push((e as Error).message); } }
      return j({ ok: true, sent, errors: errs });
    }

    // ---- пользователь
    const sbUser = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const { data: me } = await sbUser.auth.getUser();
    if (!me?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
    // свой получатель (проверяется правами пользователя): тестовое сообщение или сводка прямо сейчас
    if (!(await userOk(me.user.id, null))) return j({ ok: false, need_consent: true, error: NEED_CONSENT });   // 200: кабинет показывает текст ошибки только из ответа
    if (p.target) {
      const { data: t } = await sbUser.from('notify_targets').select('id,address,enabled').eq('id', String(p.target)).maybeSingle();
      if (!t) return j({ ok: false, error: 'Получатель не найден' }, 404);
      if (p.action === 'digest') {
        if (!t.enabled) return j({ ok: false, error: 'Получатель выключен — включите его и сохраните.' });
        const { data: d, error: de } = await adm.rpc('notify_digest_data', { p_target: t.id, p_kind: p.kind === 'evening' ? 'evening' : 'morning' });
        if (de) return j({ ok: false, error: de.message });
        const text = d ? digestText(d) : '';
        if (!text) return j({ ok: true, empty: true });
        await sendText(String(t.address), text);
        return j({ ok: true });
      }
      await sendText(String(t.address), '✅ Этот чат подключён к кабинету ESEP как получатель уведомлений.');
      return j({ ok: true });
    }
    const { data: prof } = await adm.from('profiles').select('telegram_chat_id').eq('id', me.user.id).maybeSingle();
    const chat = String(prof?.telegram_chat_id || '').trim();
    if (!chat) return j({ ok: false, need_chat: true, error: 'Укажите свой Chat ID в профиле — раздел «Уведомления в Telegram», поле «Мой Chat ID».' });

    if (p.action === 'test') {
      await sendText(chat, '✅ Telegram подключён к кабинету ESEP. Сюда будут приходить отчёты и уведомления роботов.');
      return j({ ok: true });
    }
    if (p.action === 'event') {
      // доступ к отчёту проверяем правами самого пользователя (RLS)
      const { data: ev } = await sbUser.from('events').select('id,company_id,title,body').eq('id', String(p.event_id || '')).maybeSingle();
      if (!ev) return j({ ok: false, error: 'Отчёт не найден или нет доступа' }, 404);
      if (!(await userOk(me.user.id, ev.company_id))) return j({ ok: false, need_consent: true, error: NEED_CONSENT });   // 200: кабинет показывает текст ошибки только из ответа
      const { data: firm } = await adm.from('companies').select('name').eq('id', ev.company_id).maybeSingle();
      const text = shortText(firm, ev);
      if (p.pdf) {
        const b64 = String(p.pdf).replace(/^data:[^,]*,/, '');
        if (b64.length > 20_000_000) return j({ ok: false, error: 'PDF больше 15 МБ — отправьте с отбором поменьше' }, 413);
        const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
        const name = String(p.name || 'ESEP.pdf').replace(/[\\/:*?"<>|]+/g, ' ').slice(0, 120);
        if (text.length <= 1000) await sendDoc(chat, bytes, name, text);
        else { await sendText(chat, text); await sendDoc(chat, bytes, name, '📎 ' + esc(ev.title || 'Отчёт')); }
      } else await sendText(chat, text);
      return j({ ok: true });
    }
    return j({ ok: false, error: 'action: test или event' }, 400);
  } catch (e) {
    return j({ ok: false, error: String((e as Error).message ?? e) });
  }
});
