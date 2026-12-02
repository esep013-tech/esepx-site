// «Нужен доступ к 1С»: перед работой автоматизация проверяет, открыты ли в OData базы фирмы нужные ей объекты 1С.
// Нет — пользователь видит «администратор получил сообщение», администраторам ESEP уходит сообщение в Telegram,
// в «Управлении» появляется строка; после «✓ Отработано» (с повторной проверкой базы) фирме приходит сообщение «Готово».
// verify_jwt выключен: доступ проверяется внутри.
//   check  { company_id, feature }          — участник фирмы (или администратор): { ok, missing: [{set, label}], issue_id? }
//   robots { company_id, codes: [] }        — проверка при подключении роботов (участник фирмы)
//   done   { issue_id, force? }              — администратор: повторная проверка и «Готово» (задачи администратору закрываются)
//   scan   { company_id }                    — администратор или сервер (новая фирма, смена адреса 1С): всё общее + подключённые роботы
// Сервер (x-server-key): check / robots — так же, без «кто ждёт»; dry: true — только проверить, без заявки и сообщений.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-server-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const USER = Deno.env.get('ONEC_USER') || '', PASS = Deno.env.get('ONEC_PASSWORD') || '', TOKEN = Deno.env.get('TELEGRAM_BOT_TOKEN') || '';
const SITE = 'https://esepx.kz/cabinet/';
function basic() { const b = new TextEncoder().encode(USER + ':' + PASS); let s = ''; b.forEach((x) => (s += String.fromCharCode(x))); return 'Basic ' + btoa(s); }

// что нужно каждой автоматизации (имена объектов OData). any — достаточно одного из списка.
type Need = { name: string; sets: string[]; any?: string[][] };
const NEEDS: Record<string, Need> = {
  inv: { name: 'Счета от поставщиков', sets: ['Catalog_Контрагенты', 'Catalog_ДоговорыКонтрагентов', 'Catalog_Номенклатура', 'Catalog_НоменклатурныеГруппы', 'Catalog_ВидыНоменклатуры', 'Catalog_КлассификаторЕдиницИзмерения', 'Catalog_СтавкиНДС', 'Catalog_БанковскиеСчета', 'Catalog_Банки', 'Catalog_Организации', 'Catalog_Пользователи', 'ChartOfAccounts_Типовой', 'Document_СчетНаОплатуПоставщика'] },
  inv_pp: { name: 'Счета от поставщиков — платёжное поручение', sets: ['Document_ПлатежноеПоручениеИсходящее'] },
  inv_poa: { name: 'Счета от поставщиков — доверенность', sets: ['Document_Доверенность', 'Catalog_ФизическиеЛица', 'Catalog_СотрудникиОрганизаций', 'InformationRegister_КонтактнаяИнформация', 'Catalog_ВидыКонтактнойИнформации'],
    any: [['InformationRegister_ДокументыФизическихЛиц', 'InformationRegister_ПаспортныеДанныеФизЛиц', 'InformationRegister_ПаспортныеДанныеФизическихЛиц', 'InformationRegister_УдостоверенияЛичностиФизЛиц']] },
  akt: { name: 'Акты сверки', sets: ['AccountingRegister_Типовой', 'Catalog_Контрагенты', 'Catalog_Организации'] },
  akt_make: { name: 'Акты сверки — создание акта в 1С', sets: ['Document_АктСверкиВзаиморасчетов'] },
  bank: { name: 'Выписки банка', sets: ['Catalog_Контрагенты', 'Catalog_ДоговорыКонтрагентов', 'Catalog_БанковскиеСчета', 'Catalog_Банки', 'Catalog_Пользователи', 'Catalog_СтатьиДвиженияДенежныхСредств', 'AccountingRegister_Типовой', 'ChartOfAccounts_Типовой',
    'Document_ПлатежныйОрдерСписаниеДенежныхСредств', 'Document_ПлатежныйОрдерПоступлениеДенежныхСредств', 'Document_ПлатежноеПоручениеИсходящее', 'Document_ПлатежноеПоручениеВходящее'] },
  // ---- дополнительные объекты: без них основная работа идёт, но часть возможностей молча не срабатывает. Проверяются только кнопкой «Проверить все фирмы»
  // (сверка 26.11.2026 по всем функциям сайта: bank-1c, bank-write, inv-1c, akt-1c, robot-1c)
  bank_docs: { name: 'Выписки банка — подбор счёта, реализации или поступления к оплате', sets: ['Document_СчетНаОплатуПокупателю', 'Document_СчетНаОплатуПоставщика', 'Document_РеализацияТоваровУслуг', 'Document_ПоступлениеТоваровУслуг', 'Catalog_ФизическиеЛица'] },
  bank_cash: { name: 'Выписки банка — взнос и снятие наличных (кассовые ордера)', sets: ['Document_ПриходныйКассовыйОрдер', 'Document_РасходныйКассовыйОрдер'] },
  inv_poa_extra: { name: 'Счета от поставщиков — доверенность: вид документа и руководитель', sets: ['Catalog_ДокументыУдостоверяющиеЛичность', 'InformationRegister_ОтветственныеЛицаОрганизаций'] },
  counterparty_debts_docs: { name: 'Расчёты с контрагентами — документы долга и оплаты', sets: ['Document_СчетНаОплатуПокупателю', 'Document_СчетНаОплатуПоставщика', 'Document_РеализацияТоваровУслуг', 'Document_ПоступлениеТоваровУслуг',
    'Document_ПлатежноеПоручениеВходящее', 'Document_ПлатежноеПоручениеИсходящее', 'Document_ПлатежныйОрдерПоступлениеДенежныхСредств', 'Document_ПлатежныйОрдерСписаниеДенежныхСредств', 'Document_ПриходныйКассовыйОрдер', 'Document_РасходныйКассовыйОрдер'] },
  esf_diagnostics_docs: { name: 'Диагностика — сроки ЭСФ по прочим документам отгрузки', sets: ['Document_АктОбОказанииПроизводственныхУслуг', 'Document_РеализацияУслугПоПереработке', 'Document_ВозвратТоваровОтПокупателя', 'Document_ПередачаОС', 'Document_ПередачаНМА',
    'Document_РегистрацияПрочихОперацийПоРеализованнымТоварамВЦеляхНДС'] },
  // роботы по расписанию (сервер), проверка при подключении
  unpaid_invoices: { name: 'Контроль выданных счетов на оплату', sets: ['Document_СчетНаОплатуПокупателю', 'InformationRegister_СтатусыДокументов', 'Catalog_Контрагенты', 'Document_ПлатежноеПоручениеВходящее', 'Document_ПлатежныйОрдерПоступлениеДенежныхСредств', 'Document_ПриходныйКассовыйОрдер', 'Document_РеализацияТоваровУслуг'] },
  powers_of_attorney: { name: 'Доверенности под контролем', sets: ['Document_Доверенность', 'Document_ПоступлениеТоваровУслуг', 'Document_ЭСФ', 'Document_СчетНаОплатуПоставщика', 'Catalog_ДоговорыКонтрагентов', 'Catalog_Контрагенты', 'Catalog_Номенклатура'] },
  counterparty_debts: { name: 'Расчёты с контрагентами', sets: ['AccountingRegister_Типовой', 'ChartOfAccounts_Типовой', 'Catalog_Контрагенты'] },
  // журнал оригиналов: общее + по принципу фирмы (company_robots.settings.mode: esep — доп. сведения, 1c — учёт оригиналов 1С)
  missing_docs: { name: 'Журнал отсутствующих оригиналов', sets: ['Document_РеализацияТоваровУслуг', 'Document_ПоступлениеТоваровУслуг', 'Catalog_Контрагенты', 'Document_ЭлектронныйАктВыполненныхРабот'] },
  missing_docs_esep: { name: 'Журнал отсутствующих оригиналов — разработка ЕСЕП (доп. сведения «Оригинал…» в 1С — по инструкции «(админ) Как настроить 1С» в карточке робота)', sets: ['InformationRegister_ДополнительныеСведения', 'Catalog_НаборыДополнительныхРеквизитовИСведений', 'ChartOfCharacteristicTypes_ДополнительныеРеквизитыИСведения'] },
  missing_docs_1c: { name: 'Журнал отсутствующих оригиналов — учёт оригиналов 1С (включить учёт оригиналов — инструкция «(админ) Как настроить 1С» в карточке робота)', sets: ['Constant_ИспользоватьУчетОригиналовПервичныхДокументов', 'Catalog_СостоянияОригиналовПервичныхДокументов', 'InformationRegister_СостоянияОригиналовПервичныхДокументов'] },
  esf_diagnostics: { name: 'Диагностика поступлений и реализаций', sets: ['Catalog_Контрагенты', 'Document_ПоступлениеТоваровУслуг', 'Document_РеализацияТоваровУслуг', 'Document_СНТ', 'Document_Сторнирование', 'Document_СчетФактураВыданный', 'Document_ЭСФ', 'Document_ЭлектронныйАктВыполненныхРабот', 'InformationRegister_СчетаФактурыПрекратившиеДействие', 'AccountingRegister_Типовой', 'ChartOfAccounts_Типовой'] },
};
// как объект называется в «Настройке стандартного интерфейса OData»
const KIND: Record<string, string> = { Constant: 'Константы', ChartOfCharacteristicTypes: 'Планы видов характеристик', Catalog: 'Справочники', Document: 'Документы', InformationRegister: 'Регистры сведений', AccumulationRegister: 'Регистры накопления', AccountingRegister: 'Регистры бухгалтерии', ChartOfAccounts: 'Планы счетов' };
const LABEL: Record<string, string> = { 'InformationRegister_ДокументыФизическихЛиц': 'Регистры сведений → Паспортные данные физического лица (вместе с удостоверениями личности)',
  // не публикация, а настройка самой базы (проверяется по данным 1С)
  'Setup_ДопСведенияОригинал': 'Настройка 1С → включить «Дополнительные реквизиты и сведения» и создать доп. сведения «Оригинал накладной», «Оригинал доверенности» (Булево) для реализаций и «Оригинал накладной» для поступлений — порядок в «(админ) Как настроить 1С» у робота',
  'Setup_УчетОригиналов': 'Настройка 1С → включить «Учет оригиналов первичных документов» (Администрирование → Общие настройки)' };   // в списке 1С называется не так, как в OData
// что показывать человеку: «Виды контактной информации» 1С включает сама вместе с «Контактной информацией» — отдельным пунктом не выводим
// «Документы, удостоверяющие личность» в 1С открываются вместе с «Паспортными данными физического лица» — один пункт (решение Жанны 01.12.2026)
const SAME: Record<string, string> = { 'Catalog_ДокументыУдостоверяющиеЛичность': 'InformationRegister_ДокументыФизическихЛиц' };
const vis = (m: string[]) => [...new Set(m.filter((x) => !(x === 'Catalog_ВидыКонтактнойИнформации' && m.includes('InformationRegister_КонтактнаяИнформация'))).map((x) => SAME[x] || x))];
const label = (s: string) => { if (LABEL[s]) return LABEL[s]; const [k, ...n] = s.split('_'); const nm = n.join('_').replace(/([а-яё])([А-ЯЁ])/g, '$1 $2').replace(/([А-ЯЁ])([А-ЯЁ][а-яё])/g, '$1 $2'); return (KIND[k] || k) + ' → ' + nm.charAt(0) + nm.slice(1).toLowerCase(); };

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const url = Deno.env.get('SUPABASE_URL')!, db = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    const sbUser = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const p = await req.json().catch(() => ({} as any)), act = String(p.action || '');
    let srv = false, uid: string | null = null, adm = false;
    const skey = req.headers.get('x-server-key') || '';
    if (skey) { const { data: ok } = await db.rpc('server_robot_key_ok', { p_key: skey }); if (!ok) return j({ ok: false, error: 'Нет доступа' }, 401); srv = true; }
    else { const { data: u } = await sbUser.auth.getUser(); if (!u || !u.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401); uid = u.user.id; const { data: a } = await sbUser.rpc('am_i_admin'); adm = !!a; }

    // список объектов OData базы (кэш 6 часов; fresh — заново)
    const metaOf = async (f: any, fresh = false): Promise<string[] | null> => {
      if (!fresh) { const { data: c } = await db.from('onec_meta').select('sets,at').eq('company_id', f.id).maybeSingle(); if (c && Date.now() - Date.parse(c.at) < 6 * 3600e3 && c.sets.length) return c.sets; }
      const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 60000);
      try {
        const r = await fetch(String(f.onec_url).replace(/\/+$/, '') + '/odata/standard.odata/$metadata', { headers: { Authorization: basic() }, signal: ctl.signal });
        if (r.status !== 200) return null;
        const sets = [...new Set([...(await r.text()).matchAll(/EntitySet Name="([^"]+)"/g)].map((x) => x[1]))];
        await db.from('onec_meta').upsert({ company_id: f.id, sets, at: new Date().toISOString() });
        return sets;
      } catch { return null; } finally { clearTimeout(t); }
    };
    // журнал оригиналов: кроме публикации — настроена ли сама база (доп. сведения «Оригинал…» / включён учёт оригиналов)
    const od = async (f: any, path: string) => { const ctl = new AbortController(); const t = setTimeout(() => ctl.abort(), 40000);
      try { const r = await fetch(String(f.onec_url).replace(/\/+$/, '') + '/odata/standard.odata/' + path, { headers: { Accept: 'application/json', Authorization: basic() }, signal: ctl.signal }); return r.ok ? (await r.json()).value || [] : null; }
      catch { return null; } finally { clearTimeout(t); } };
    const needMiss = async (f: any, ft: string, sets: string[]) => {
      const m = missingOf(sets, NEEDS[ft]);
      try {
        if (ft === 'missing_docs_esep' && !m.includes('Catalog_НаборыДополнительныхРеквизитовИСведений') && !m.includes('ChartOfCharacteristicTypes_ДополнительныеРеквизитыИСведения')) {
          const st = await od(f, 'Catalog_НаборыДополнительныхРеквизитовИСведений?$format=json&$select=PredefinedDataName,ДополнительныеСведения');
          const ch = await od(f, 'ChartOfCharacteristicTypes_ДополнительныеРеквизитыИСведения?$format=json&$select=Ref_Key,Description,ЭтоДополнительноеСведение&$filter=' + encodeURIComponent('DeletionMark eq false'));
          if (st && ch) {
            const nm = new Map(ch.filter((x: any) => x['ЭтоДополнительноеСведение']).map((x: any) => [x.Ref_Key, String(x.Description || '')]));
            const ok = (pre: string) => { const s2 = st.find((x: any) => x.PredefinedDataName === pre); return !!s2 && (s2['ДополнительныеСведения'] || []).some((r: any) => /оригинал|наличие/i.test(String(nm.get(r['Свойство_Key']) || '')) && !/дов/i.test(String(nm.get(r['Свойство_Key']) || ''))); };
            if (!ok('Документ_РеализацияТоваровУслуг') || !ok('Документ_ПоступлениеТоваровУслуг')) m.push('Setup_ДопСведенияОригинал');
          }
        }
        if (ft === 'missing_docs_1c' && !m.includes('Constant_ИспользоватьУчетОригиналовПервичныхДокументов')) {
          const c = await od(f, 'Constant_ИспользоватьУчетОригиналовПервичныхДокументов?$format=json');
          if (c && c[0] && c[0].Value === false) m.push('Setup_УчетОригиналов');
        }
      } catch { /* проверка настройки не обязательна */ }
      return m;
    };
    const missingOf = (sets: string[], need: Need) => { const S = new Set(sets), m = need.sets.filter((x) => !S.has(x)); (need.any || []).forEach((g) => { if (!g.some((x) => S.has(x))) m.push(g[0]); }); return m; };
    const tgAdmins = async (text: string) => {
      if (!TOKEN) return;
      const { data: ads } = await db.from('platform_admins').select('user_id'); const ids = (ads || []).map((a: any) => a.user_id); if (!ids.length) return;
      const { data: ps } = await db.from('profiles').select('telegram_chat_id').in('id', ids).not('telegram_chat_id', 'is', null);
      for (const pr of ps || []) { const c = String(pr.telegram_chat_id || '').trim(); if (!c) continue;
        await fetch('https://api.telegram.org/bot' + TOKEN + '/sendMessage', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ chat_id: c, text: text.slice(0, 3900) + '\n\n' + SITE + '#admin', disable_web_page_preview: true }) }).catch(() => null); }
    };
    // принцип журнала оригиналов у фирмы → какие объекты 1С ему нужны
    const mdFeat = async (cid: string) => {
      const { data: l } = await db.from('company_robots').select('settings,robots!inner(code)').eq('company_id', cid).eq('robots.code', 'missing_docs').maybeSingle();
      return (l as any)?.settings?.mode === '1c' ? 'missing_docs_1c' : 'missing_docs_esep';
    };
    // общая задача «Открыть доступ к 1С — по фирмам»: одна открытая на администратора; фирма добавляется строкой, объекты — её чек-листом
    const TASK_T = 'Открыть доступ к 1С — по фирмам';
    const hk = (x: string) => 'o' + [...x].reduce((h, c) => (h * 31 + c.charCodeAt(0)) >>> 0, 7).toString(36);
    const taskAdd = async (f: any, need: Need, missing: string[]): Promise<string[]> => {
      const { data: ads } = await db.from('platform_admins').select('user_id'); const tids: string[] = [];
      const today = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
      for (const a of ads || []) {
        let { data: t } = await db.from('user_tasks').select('id').eq('title', TASK_T).eq('assignee_id', a.user_id).in('status', ['new', 'work']).order('created_at', { ascending: false }).limit(1).maybeSingle();
        if (!t) ({ data: t } = await db.from('user_tasks').insert({ title: TASK_T, created_by: a.user_id, assignee_id: a.user_id, due_date: today,
          body: 'По каждой фирме: в её 1С — Администрирование → Настройка автоматического REST-сервиса (в старых версиях — «Настройка стандартного интерфейса OData») → вкладка «Состав» — отметьте объекты из чек-листа под фирмой и сохраните. Потом «✓ Отработано» в «Управлении» → «Доступ к 1С»: кабинет проверит базу, пользователям придёт «Готово», фирма в задаче отметится сама. Все фирмы отмечены — задача закроется.' }).select('id').single());
        if (!t?.id) continue;
        const { data: row } = await db.from('user_task_firms').select('subs').eq('task_id', t.id).eq('company_id', f.id).maybeSingle();
        const subs: any[] = Array.isArray(row?.subs) ? [...row!.subs] : [];
        for (const x of vis(missing)) { const k = hk(x); if (!subs.some((u) => u.key === k)) subs.push({ key: k, name: label(x) + ' · ' + need.name }); }
        if (row) await db.from('user_task_firms').update({ subs, done_at: null, done_by: null }).eq('task_id', t.id).eq('company_id', f.id);
        else await db.from('user_task_firms').insert({ task_id: t.id, company_id: f.id, subs });
        tids.push(t.id);
      }
      return tids;
    };
    // общая задача после проверки базы: у фирмы сами ставятся галочки на объектах, которые уже открыты (их нет ни в одной открытой заявке фирмы);
    // открытых заявок по фирме не осталось — фирма отмечена; отмечены все фирмы — задача закрыта. Старые отдельные задачи закрываются целиком
    const taskDone = async (is: any) => {
      const ids: string[] = is.task_ids || []; if (!ids.length) return;
      const now = new Date().toISOString();
      const { data: ts } = await db.from('user_tasks').select('id,title,status').in('id', ids);
      const { data: op } = await db.from('onec_issues').select('missing').eq('company_id', is.company_id).eq('status', 'open');
      const openKeys = new Set((op || []).flatMap((o: any) => vis(o.missing || []).map(hk)));
      for (const t of ts || []) {
        if (t.title !== TASK_T) { if (is.status === 'done') await db.from('user_tasks').update({ status: 'done', done_at: now, updated_at: now }).eq('id', t.id).neq('status', 'done'); continue; }
        const { data: row } = await db.from('user_task_firms').select('subs').eq('task_id', t.id).eq('company_id', is.company_id).maybeSingle(); if (!row) continue;
        const keys: string[] = (Array.isArray(row.subs) ? row.subs : []).map((u: any) => String(u.key));
        const on = keys.filter((k) => !openKeys.has(k)), off = keys.filter((k) => openKeys.has(k));
        if (off.length) await db.from('user_task_subs').delete().eq('task_id', t.id).eq('company_id', is.company_id).in('key', off);
        if (on.length) { const { data: have } = await db.from('user_task_subs').select('key').eq('task_id', t.id).eq('company_id', is.company_id); const hs = new Set((have || []).map((h: any) => h.key));
          const add = on.filter((k) => !hs.has(k)).map((k) => ({ task_id: t.id, company_id: is.company_id, key: k, done_by: uid })); if (add.length) await db.from('user_task_subs').insert(add); }
        if ((op || []).length) { await db.from('user_task_firms').update({ done_at: null, done_by: null }).eq('task_id', t.id).eq('company_id', is.company_id);
          if (on.length && t.status === 'new') await db.from('user_tasks').update({ status: 'work', updated_at: now }).eq('id', t.id); else await db.from('user_tasks').update({ updated_at: now }).eq('id', t.id);
          continue; }
        await db.from('user_task_firms').update({ done_at: now, done_by: uid }).eq('task_id', t.id).eq('company_id', is.company_id);
        const { count: open } = await db.from('user_task_firms').select('company_id', { count: 'exact', head: true }).eq('task_id', t.id).is('done_at', null);
        await db.from('user_tasks').update(open ? { status: 'work', updated_at: now } : { status: 'done', done_at: now, updated_at: now }).eq('id', t.id).neq('status', 'done');
      }
    };
    // заявка администратору: одна открытая на фирму и автоматизацию; ждущие пользователи добавляются
    // несколько автоматизаций за одну проверку — ОДНО сообщение в Telegram на фирму (решение Жанны 01.12.2026)
    type Buf = { f: any; who: string; items: { name: string; missing: string[]; upd: boolean }[] };
    const PATH = 'Открыть в 1С: Администрирование → Настройка автоматического REST-сервиса (в старых версиях — «Настройка стандартного интерфейса OData») → вкладка «Состав»';
    const flush = async (b: Buf) => {
      if (!b.items.length) return;
      const upd = b.items.every((x) => x.upd);
      await tgAdmins('🔑 Нужен доступ к 1С' + (upd ? ' (обновлено)' : '') + '\nФирма: ' + b.f.name + (b.who ? '\nЖдёт: ' + b.who : '') + '\n' + PATH + ':\n'
        + b.items.map((x) => '\n«' + x.name + '»:\n' + vis(x.missing).map((m) => '• ' + label(m)).join('\n')).join('\n') + '\n\nКогда откроете — отметьте «Отработано» в «Управлении».');
    };
    const report = async (f: any, feature: string, missing: string[], buf?: Buf) => {
      const need = NEEDS[feature];
      const { data: ex } = await db.from('onec_issues').select('id,missing,waiting').eq('company_id', f.id).eq('feature', feature).eq('status', 'open').maybeSingle();
      if (ex) {
        const waiting = uid && !adm && !ex.waiting.includes(uid) ? [...ex.waiting, uid] : ex.waiting, changed = missing.join('|') !== (ex.missing || []).join('|');
        await db.from('onec_issues').update({ missing, waiting, updated_at: new Date().toISOString() }).eq('id', ex.id);
        if (changed) { try { await taskAdd(f, need, missing); } catch { /* не критично */ } }
        if (changed) { if (buf) buf.items.push({ name: need.name, missing, upd: true }); else await tgAdmins('🔑 Нужен доступ к 1С (обновлено)\nФирма: ' + f.name + '\nАвтоматизация: ' + need.name + '\nОткрыть в «Настройке стандартного интерфейса OData»:\n' + vis(missing).map((x) => '• ' + label(x)).join('\n')); }
        return ex.id;
      }
      const { data: ins } = await db.from('onec_issues').insert({ company_id: f.id, feature, feature_name: need.name, missing, waiting: uid && !adm ? [uid] : [] }).select('id').single();
      // задача администраторам ESEP — ОДНА на все фирмы: фирма — пункт, под ней чек-лист объектов, которые открыть в 1С (решение Жанны 26.11.2026)
      try { const tids = await taskAdd(f, need, missing); if (ins?.id && tids.length) await db.from('onec_issues').update({ task_ids: tids }).eq('id', ins.id); } catch { /* задача не создалась — заявка и Telegram остаются */ }
      let who = ''; if (uid) { const { data: pr } = await db.from('profiles').select('full_name').eq('id', uid).maybeSingle(); who = pr?.full_name || ''; }
      if (buf) { buf.items.push({ name: need.name, missing, upd: false }); if (who && !adm) buf.who = who; return ins?.id || null; }
      await tgAdmins('🔑 Нужен доступ к 1С\nФирма: ' + f.name + '\nАвтоматизация: ' + need.name + (who ? '\nЖдёт: ' + who : '') + '\nОткрыть в 1С: Администрирование → Настройка автоматического REST-сервиса (в старых версиях — «Настройка стандартного интерфейса OData») → вкладка «Состав»:\n' + vis(missing).map((x) => '• ' + label(x)).join('\n') + '\nКогда откроете — отметьте «Отработано» в «Управлении».');
      return ins?.id || null;
    };
    const firmOf = async (id: string) => {
      if (!/^[0-9a-f-]{36}$/i.test(id)) return null;
      if (!srv && !adm) { const { data: mine } = await sbUser.from('companies').select('id').eq('id', id).maybeSingle(); if (!mine) return null; }   // участник фирмы (RLS)
      const { data: f } = await db.from('companies').select('id,name,onec_url').eq('id', id).maybeSingle(); return f;
    };

    if (act === 'check' || act === 'robots') {
      const f = await firmOf(String(p.company_id || '')); if (!f) return j({ ok: false, error: 'Нет доступа к фирме' }, 403);
      if (!f.onec_url) return j({ ok: true, skip: true, missing: [] });
      let feats = act === 'check' ? [String(p.feature || '')] : (Array.isArray(p.codes) ? p.codes.map(String) : []).filter((c: string) => NEEDS[c]);
      if (act === 'check' && !NEEDS[feats[0]]) return j({ ok: false, error: 'Неизвестная автоматизация' }, 400);
      if (act === 'robots' && feats.includes('missing_docs')) feats = [...feats, await mdFeat(f.id)];
      const sets = await metaOf(f); if (!sets) return j({ ok: true, skip: true, missing: [], note: '1С не ответила — проверка пропущена' });
      const out: any[] = [], buf: Buf = { f, who: '', items: [] };
      for (const ft of feats) {
        let miss = await needMiss(f, ft, sets);
        if (miss.length) { const fresh = await metaOf(f, true); if (fresh) miss = await needMiss(f, ft, fresh); }   // кэш мог устареть — проверить заново
        if (miss.length) out.push({ feature: ft, name: NEEDS[ft].name, missing: vis(miss).map((x) => ({ set: x, label: label(x) })), issue_id: p.dry && srv ? null : await report(f, ft, miss, buf) });
      }
      await flush(buf);
      if (act === 'check') return j({ ok: true, missing: out[0]?.missing || [], issue_id: out[0]?.issue_id || null });
      return j({ ok: true, robots: out });
    }

    if (act === 'scan') {
      if (!srv && !adm) return j({ ok: false, error: 'Только для администратора ESEP' }, 403);
      const { data: f } = await db.from('companies').select('id,name,onec_url').eq('id', String(p.company_id || '')).maybeSingle();
      if (!f || !f.onec_url) return j({ ok: true, skip: true, robots: [] });
      const sets = await metaOf(f, true); if (!sets) return j({ ok: true, skip: true, robots: [], note: '1С не ответила' });
      // и включённые роботы, и подключённые, но ещё не «Готов к работе» (setup): доступ нужно открыть до включения
      const { data: rs } = await db.from('company_robots').select('robots(code)').eq('company_id', f.id).or('enabled.eq.true,status.eq.setup');
      const feats = ['bank', 'bank_docs', 'bank_cash', 'inv', 'inv_pp', 'inv_poa', 'inv_poa_extra', 'akt', 'akt_make', ...((rs || []).map((r: any) => r.robots?.code).filter((c: string) => NEEDS[c]).flatMap((c: string) => NEEDS[c + '_docs'] ? [c, c + '_docs'] : [c]))];
      if (feats.includes('missing_docs')) feats.push(await mdFeat(f.id));
      const out: any[] = [], buf: Buf = { f, who: '', items: [] };
      for (const ft of [...new Set(feats)]) { const miss = await needMiss(f, ft, sets); if (miss.length) out.push({ feature: ft, name: NEEDS[ft].name, missing: vis(miss).map((x) => ({ set: x, label: label(x) })), issue_id: await report(f, ft, miss, buf) }); }
      await flush(buf);
      return j({ ok: true, robots: out });
    }
    if (act === 'done') {
      if (!adm) return j({ ok: false, error: 'Только для администратора ESEP' }, 403);
      const { data: is } = await db.from('onec_issues').select('*').eq('id', String(p.issue_id || '')).maybeSingle(); if (!is) return j({ ok: false, error: 'Заявка не найдена' });
      if (is.status === 'done') return j({ ok: true, already: true });
      const { data: f } = await db.from('companies').select('id,name,onec_url').eq('id', is.company_id).maybeSingle();
      const sets = f ? await metaOf(f, true) : null, miss = sets ? (NEEDS[is.feature] ? await needMiss(f, is.feature, sets) : missingOf(sets, { name: '', sets: is.missing })) : is.missing;
      if (!p.force && sets && miss.length) { await db.from('onec_issues').update({ missing: miss, updated_at: new Date().toISOString() }).eq('id', is.id); try { await taskDone({ ...is, missing: miss }); } catch { /* галочки не обновились */ } }
      if (!p.force && sets && miss.length) return j({ ok: false, still: vis(miss).map((x: string) => ({ set: x, label: label(x) })), error: 'В 1С ещё закрыто: ' + vis(miss).map(label).join('; ') });
      await db.from('onec_issues').update({ status: 'done', done_at: new Date().toISOString(), done_by: uid, missing: miss, updated_at: new Date().toISOString() }).eq('id', is.id);
      try { await taskDone({ ...is, status: 'done' }); } catch { /* задача не отметилась — заявка всё равно закрыта */ }
      // сообщение фирме: «Готово» (уходит и в Telegram получателям, как другие сообщения)
      if ((is.waiting || []).length) await db.from('events').insert({ company_id: is.company_id, title: 'Доступ к 1С открыт — «' + is.feature_name + '» снова работает', body: 'Администратор ESEP открыл в 1С всё, что нужно для «' + is.feature_name + '». Можно продолжать работу.', severity: 'info', status: 'new' });
      return j({ ok: true });
    }
    return j({ ok: false, error: 'Неизвестное действие' }, 400);
  } catch (e) { return j({ ok: false, error: (e as Error).message || 'Ошибка' }); }
});
