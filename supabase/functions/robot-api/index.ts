// API для роботов ESEP (UiPath и др.). Заголовок: x-robot-key — ключ робота (robot_keys.scope = 'robot');
//   ключ компьютера ESEP для почтового ящика ЭЦП (scope = 'inbox') — только inbox_* (08.12.2026) и out_* — выдача ключей владельцу (10.12.2026)
//   ключ компьютера ESEP для копий хранилища (scope = 'backup') — только backup_latest / backup_report (10.12.2026)
//   и onec_vault_* (ключ почтового ящика) — копия пароля «Робота» 1С в хранилище ESEP (10.12.2026)
// jobs        {robot}                       -> фирмы, где робот готов к работе
// run_take    {robot, run_id?}              -> задание: дата проверки + фирмы (из очереди или плановое на все фирмы)
// run_finish  {robot, run_id, status, note} -> закрыть задание (done | error)
// event       {robot, bin|company_id, title, body, severity, file_url?, run_id?, table?, quiet?} -> сообщение в кабинет
//             quiet=true -> отчёт «для сведения»: сразу «выполнено», не попадает в счётчик новых (v8)
// status      {robot, bin|company_id, key, label, at?} -> тихая отметка у фирмы (без уведомлений), новая заменяет старую.
// eds         {robot, bin|company_id, valid_until:'yyyy-mm-dd'} -> срок действия ЭЦП в профиль фирмы (только робот может менять)
//             Фирмы нет в кабинете / БИН не 12 цифр -> {ok:true, updated:0} (робот не падает)
// error       {robot, text, bin|company_id?, firm?} -> ошибка во вкладку «Ошибки» (для роботов без run_take). Фирма не обязательна.
// Длинные формы собственности из 1С (Товарищество с ограниченной ответственностью...) сокращаются: ТОО, ИП, АО...
// v11: робот с robots.executor='server' работает на сервере кабинета — run_take/jobs для UiPath возвращают пустой список.
// v13: фирмы в архиве (companies.archived_at) роботы не видят; по БИН — только действующие фирмы,
//      а если таких несколько — та, где подключён этот робот.
// v14: Мониторинг КН — недельный цикл по фирме:
// kn_day   {robot:'kn_monitoring'} -> {run, run_day, firms_left} — есть ли сегодня работа (день проверки и не все фирмы готовы)
// kn_plan  {robot:'kn_monitoring', bin, force?} -> {ls_request, ls_process, kn, reports:[{form,period_text,due}], done}
// kn_step  {robot, bin, step:'ls_request'|'ls'|'kn'|'reports'|'kgd'|'notices'|'profile', status:'done'|'wait'|'error', note?}
// tax_docs {robot, bin, rows:[{столбец:значение}] | JSON-строка} -> разбор «Мои документы», итог в tax_filings,
//          тихая отметка tax_check, сообщение — только если срок прошёл или осталось ≤ 7 дней
// v22: sync_done {robot:'esf_diagnostics', onec_url|bin|company_id} -> задание серверной проверке по фирме (после синхронизации UiPath)
// v21: Apps Script (executor='apps_script'): run_take без run_id не создаёт плановое задание на все фирмы
// v19: отметка tax_check — заголовок за период + строка по каждой ФНО (номер, дата принятия, вид)
// v18: условные формы (328) — напоминание до срока «если был ввоз»
// v17: месячные формы (328.00) и «условные» формы — без отчёта не ошибка
// v16: tax_docs запоминает все формы фирмы (tax_form_seen → подсказки «добавить в профиль?»), учитывает несколько ОГД
// v23: tax_form_seen.acc_* — последняя принятая сдача формы и коды ОГД в порядке «Мои документы» (коды УГД в «Реквизиты», kn_ugd)
// v24: запуск из фирмы («↻ Обновить сейчас», заявка uipath_queue started с company_id) — робот работает только с этой фирмой:
//      firms / jobs — только фирма заявки (у «Статистики» — фирмы задания robot_runs из ref_id, оно переводится в running);
//      run_take без run_id — сначала задание заявки; kn_plan по другой фирме — «делать нечего»; sync_done — только фирма заявки.
//      Плановая заявка без фирмы (company_id null) и без заявки — как раньше, все фирмы.
// v25: requisites {robot:'statistics', bin|company_id, run_id?, raw:[{label,value}] | {подпись:значение} | JSON-строка}
//      — «Мой профиль» кабинета статистики: сервер раскладывает подписи по полям (ОКЭД основной/вторичные, КАТО, КРП, КФС, КСЭ, КОПФ,
//      адрес, руководитель, дата регистрации, телефон, e-mail) → companies.stat_card (stat_card_save); пустое в «Реквизитах» заполняется
//      само, остальное — только в снимке (принимают через «Сверить с госпорталами»). Только от «Статистики», только у фирм, где она подключена;
//      с run_id — только фирма этого задания (запуск из фирмы — только эта фирма). Нет фирмы / не 12 цифр / в профиле нет БИН -> {ok:true, updated:0}
// v26: requisites — подписи «Мой профиль» как на сайте («БИИН / ИИН», «Като», «Основной/Вторичный код ОКЭД» парами, «Контактное лицо…»,
//      численность, «КРП (без филиалов)», «Тип правовой единицы», «Экономическая активность»); значения приводятся к нашим правилам
//      (_shared/text_norm.ts: ФИО не капсом, адрес/КАТО, ОКЭД — как предложение). Адрес из статистики в «Реквизиты» не идёт.
// v27: requisites {robot:'kn_monitoring', bin, run_id?, items:[{section,group?,label,value} | {table,head,rows}] | {items} | JSON-строка}
//      — профиль кабинета налогоплательщика (knp.kgd.gov.kz/profile, скрипт ops/uipath/knp_profile.js): разбор в knp.ts → companies.kgd_card
//      (kgd_card_save: пустое в «Реквизитах» заполняется само, изменения адреса, УГД, статуса, НДС, ККМ — задача). Только от «Мониторинга КН»
//      у фирм, где он подключён; ИИН/БИН в профиле = фирма; запуск из фирмы — только эта фирма. kn_plan отдаёт requisites:true при каждой
//      проверке КН (kn) и по «↻ Обновить сейчас»; старый процесс флаг не читает. Адрес — полный (в «Реквизиты»), короткий addr_short — для показа (_shared/addr.ts).
// v28: заявка очереди с mode = 'requisites' («⟳ Сверить с госпорталами» в фирме): kn_plan по фирме заявки — только requisites:true
//      (done/kn/ls/reports — false/пусто), kn_day — run:true; uipath_queue_prepare цикл КН не сбрасывает.
// 06.12.2026: vault_firms {} -> {count, firms:[{bin,name}]} — все действующие фирмы (не в архиве, БИН 12 цифр) для хранилища паролей ЭЦП
//      (задание ops/esep-pc/vault-sync.ps1). Только ключ робота, поле robot не нужно (служебное, «роботом» у фирм не появляется).
//      Только БИН и короткое название — без адреса 1С, Chat ID, логинов (решение Жанны 06.12.2026).
// 08.12.2026: vault_report {bins:[БИН…]} -> {ok, marked} — компьютер ESEP (vault-sync.ps1) сообщает, у каких фирм ключ ЭЦП есть в хранилище
//      (пароль записи и «Путь к ЭЦП» или вложение .p12/.pfx) → companies.ecp_vault_at = now(). Только БИН, без паролей и путей; ключ робота,
//      поле robot не нужно. БИН, которых нет в отчёте, не трогаются. Напоминание «нет ключа ЭЦП» в кабинете — пока нет свежего отчёта, молчит.
// 09.12.2026: vault_report {bins, yandex?} — bins: у кого прежний ключ лежит в папке ключей компьютера ESEP (C:\ESEP\ЭЦП\<БИН>\прежний\);
//      yandex — сколько записей ещё ссылаются на ключ вне этой папки (только число → «Управление → Ошибки»). Ключ ЭЦП «есть» — только загруженный
//      в кабинете; прежний ключ — строка «загрузите ключ ЭЦП в кабинет» (карточка 2026-12-09-ecp-tolko-kabinet).
// 08.12.2026: почтовый ящик ЭЦП и паролей порталов (ops/esep-pc/vault-inbox.ps1, логика — inbox.ts), только ключ почтового ящика, без поля robot:
//      inbox_take {limit?} -> {count, items:[{id, company_id, bin, name, short_no, kind, kid, env, meta}]} — конверты (шифротекст), повтор через 15 мин без ответа;
//      inbox_done {id, file:{name, valid_from, valid_to, owner_iin, owner_bin, owner_name, org, alg}} — принято: шифротекст стёрт, у фирмы «Принят»,
//      срок ЭЦП → companies.eds_valid_until; администратору — «Фирма №N: принят / заменён ключ ЭЦП»;
//      inbox_error {id, code, text} — bad_password | wrong_owner | expired | bad_file | not_found_vault | bad_env — окончательно (клиенту «Не принят»),
//      иначе (vault_down и пр.) — конверт снова ждёт, видно в «Управление → Ошибки».
//      Только ключом с robot_keys.scope = 'inbox' (обычный ключ робота — 403; ключ ящика для других действий — 403).
//      file.pending = 'true' — ГОСТ-ключ не проверен, прежний остаётся действующим, администраторам — задача (решение Жанны 08.12.2026).
// v29: пункты проверки «Мониторинга КН» (что прочитано сегодня — чипы на странице робота, public.kn_points / kn_points_today):
//      kn_step — ещё шаги kgd («Сообщения от КГД»), notices (уведомления), profile (профиль); прежние ls_request/ls/kn/reports — как раньше
//      в kn_step и дополнительно в kn_point, новые — только в kn_point (kn_step SQL их не знает). requisites от kn_monitoring:
//      сохранён → profile done, пустой профиль → profile error; tax_docs → reports done. Только фирма из заявки, как в v24.
// v30: заявка «Статистике» с mode = 'requisites' («⟳ Сверить с госпорталами», Жанна 08.12.2026: «проверяются и отчёты») — firms / jobs / run_take
//      отдают mode: 'requisites' | 'full' (firms / jobs — и «Мониторингу КН» по его заявке requisites, для журнала) и у каждой фирмы only_requisites: true | false
//      (только «Статистика»). С only_requisites процесс «Статистика» читает только
//      «Мой профиль» (requisites) и отчёты не проверяет (event / status stat_check не шлёт — прежний отчёт и отметка остаются). Старый процесс
//      признак не читает — работает как раньше. Задание robot_runs заявки закрывает очередь (uipath_queue_mark), как в v24.
// 09.12.2026: eds {valid_until} — у фирмы с принятым кабинетным ключом ЭЦП срок не перезаписывается (срок — по ключу кабинета),
//      срок ключа, по которому вошёл робот, — companies.eds_robot_until (для сведения); ответ: updated, cabinet_key, note.
// 09.12.2026: автопроверка ГОСТ-ключа ЭЦП (ops/esep-pc/vault-gost.ps1, логика — gost.ts), ключ робота (scope 'robot'), поле robot не нужно:
//      gost_list {} -> {count, items:[{company_id, bin, name, short_no, file_name, mode:'pending'|'active', uploaded_at, tries, check_at}]}
//      gost_checked {bin, result:'ok'|код, cert:{iin, bin, owner, org, from, to, issuer, alg, serial}, text?} — ok перепроверяется
//      (владелец = фирма, срок), окончательные коды bad_password | wrong_owner | expired | revoked | bad_file, остальное — временная неудача.
// 08.12.2026 22:57 (решение Жанны): процесс UiPath «Проверка ключа ЭЦП» не используется — ключ принимается, только если браузер прочитал его
//      целиком, компьютер ESEP кладёт его сразу. gost_list / gost_checked остаются для ручной страницы. Ключи прежней схемы (check / need_check),
//      у которых браузер уже прочитал сертификат, доводит vault-inbox.ps1 ключом почтового ящика:
//      inbox_gost_list {} -> {count, items:[{company_id, bin, name, short_no, file_name, mode:'pending'|'active', cert:{valid_from, valid_to, owner_iin, owner_bin, owner_name, org, alg}}]}
//      inbox_gost_done {bin} — хранилище переключено → gost_checked(ok) с сертификатом из кабинета (сервер ещё раз сверяет владельца и срок).
//      inbox_gost_skip {bin, code, text} — сам не переключить (владелец / срок не прошли строгую сверку, в хранилище нет ключа): причина один раз —
//      «Управление» → «Ошибки» и задача администраторам; ключ уходит из inbox_gost_list до новой загрузки.
// 10.12.2026: выдача утерянных ключей и паролей владельцу фирмы (ops/esep-pc/vault-outbox.ps1, логика — outbox.ts), только ключ почтового ящика:
//      out_take {limit?} -> {count, items:[{id, company_id, bin, short_no, kind, pubkey}]} — заявки, подтверждённые администратором ESEP
//      («Управление» → «Выдача ключей»); повтор через 15 мин без ответа. kind: ecp | ecp_old | ecp_pass | esf … mail | onec_user;
//      пароль «Робота» 1С не выдаётся (SQL такую заявку не принимает).
//      out_done {id, env:{v:1, ek, iv, ct}, meta:{files, names, legacy}} — шифротекст под ключ браузера владельца (сервер не расшифрует),
//      у владельца «Готово — скачать до …» (24 ч, один раз);
//      out_error {id, code, text} — not_found_vault | no_file | bad_pubkey | refused | too_big — окончательно (владельцу причина),
//      иначе (vault_down и пр.) — заявка снова ждёт, видно в «Управление» → «Выдача ключей».
// 10.12.2026: ночная копия хранилища Vaultwarden на компьютер ESEP (ops/esep-pc/vault-backup.ps1, логика — backup.ts), только ключ вида 'backup':
//      backup_latest {} -> {name, size, sha256, kid, at, path, expires_in} — последняя копия сервера (ops/kz/vault-backup.sh) в бакете esep-backup;
//      path — подписанная ссылка на чтение от корня базы (/storage/v1/object/sign/…), 10 минут; копий нет -> {ok:true, none:true}.
//      backup_report {name, sha256, size, ok, skip?, kept, error?} — отчёт компьютера ESEP -> private.backup_log («Управление» → «Ошибки»).
//      vault_report {…, nocopy?} — сколько действующих ключей ЭЦП не удалось положить вложением в запись фирмы (только число).
// 10.12.2026: копия пароля «Робота» 1С в хранилище ESEP (ops/esep-pc/vault-inbox.ps1, карточка 2026-12-10-robot-v-vault-i-kopii), только ключ почтового ящика:
//      onec_vault_take {limit?} -> {count, items:[{id, base, kid, env, firms}]} — конверты на базу 1С (шифротекст, AAD onec|<база>|<kid>),
//      повтор через 15 мин без ответа; onec_vault_done {id} — запись в хранилище сделана: конверт стёрт, у базы «копия в хранилище» с датой;
//      onec_vault_error {id, code, text} — bad_env окончательно (конверт стёрт, «⚠» в «Управление» → «Доступ к 1С»), иначе — снова ждёт.
//      Клиентам пароль «Робота» не выдаётся (out_* его не знают); в журнал функции — только id и код.
// 11.12.2026: «Даты запрета изменения» 1С переключает сайт (решение Жанны 10:01, карточка 2026-12-11-daty-zapreta-sait, логика — _shared/daty_zapreta.ts),
//      ключ робота, поле robot не нужно; база — адрес 1С действующей фирмы кабинета (onec_url), пароль «Робота» базы — на сервере:
//      daty_off {onec_url, run?, firm?} -> {ok, changed, status:'off'|'skip', was:{use, full}, text} — обе галочки включены: запомнить исходные
//        (уже выключено сайтом — исходные не трогать) и выключить «Применять дату запрета для полных прав»; иначе — skip, ничего не трогать; ошибка (констант нет в OData, 1С не ответила) -> {ok:false, code, error} — фирма с ошибкой, 1С не открывать;
//      daty_restore {onec_url, run?, firm?} -> {ok, nothing?, text | error} — вернуть исходные и проверить; ошибка — сайт сам пишет в «Управление → Ошибки»
//        и повторяет. run — отметка запуска робота (страховка daty-watch в onec-enroll не трогает базу идущего запуска).
//      error от «Диагностики» (ошибка по фирме) — даты запрета, выключенные для последнего запуска, сайт возвращает сразу.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { shortForms, shortDeep } from './short.ts';
import { robotOn } from '../_shared/robot_on.ts';
import { normText, normModeOf } from '../_shared/text_norm.ts';
import { kgdCard } from './knp.ts';
import { vaultBins, vaultFirms, vaultLeft } from './vault.ts';
import { inboxAdminText, inboxCode, inboxFile, inboxGostSkipText, inboxGostText } from './inbox.ts';
import { outCode, outEnv, outMeta } from './outbox.ts';
import { BACKUP_BUCKET, BACKUP_LINK_SEC, backupName, backupReport, keyNeed, keyRefuse, signPath } from './backup.ts';
import { gostAdminText, gostCert, gostCode, gostVerdict } from './gost.ts';
import { firmRef, tgAdminSend } from '../_shared/tg_admin.ts';
import { uipathFake, uipathJob, uipathToken } from '../_shared/uipath.ts';
import { onecBase, onecHostPublic } from '../_shared/onec_auth.ts';
import { datyOff, datyRestore, datyRestoreOpen } from '../_shared/daty_zapreta.ts';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const json = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json; charset=utf-8' } });

function lastDayPrevMonth(): string {
  const now = new Date(Date.now() + 5 * 3600e3);
  return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 0)).toISOString().slice(0, 10);
}

async function activeCompanies(robotId: string, only?: string[]) {
  let q = db.from('company_robots').select('company_id,status,enabled,is_trial,trial_until,companies!inner(name,full_name,bin,archived_at)')
    .eq('robot_id', robotId).eq('status', 'active').eq('enabled', true).is('companies.archived_at', null);
  if (only) q = q.in('company_id', only);
  const { data, error } = await q;
  if (error) throw new Error(error.message);
  const now = Date.now();
  return (data ?? [])
    .filter((r: any) => robotOn(r, now))
    .map((r: any) => ({ company_id: r.company_id, name: r.companies?.name, full_name: r.companies?.full_name, bin: r.companies?.bin, is_trial: r.is_trial, trial_until: r.trial_until }));
}

// v24: заявка очереди «↻ Обновить сейчас» по фирме, которая сейчас на компьютере ESEP (status started); плановая без фирмы — null.
// Заявка действует только для своего задания UiPath: started не старше 3 ч и задание сейчас активно (Pending / Running / Resumed);
// номера задания ещё нет — активна первые 2 мин; заглушка теста (UIPATH_FAKE) — активна, пока заявка started.
// Не удалось спросить UiPath — заявку не учитываем: плановый запуск по всем фирмам важнее.
const JOB_ON = ['Pending', 'Running', 'Resumed'];
// v30: «Статистика» по заявке «только реквизиты» — признак для процесса UiPath
const statReqOnly = (robotCode: string, mq: { mode: string | null } | null) => robotCode === 'statistics' && !!mq && mq.mode === 'requisites';

async function manualQueue(robotCode: string): Promise<{ company_id: string; ref_id: string | null; mode: string | null } | null> {
  const { data } = await db.from('uipath_queue').select('company_id,ref_id,mode,job_id,started_at,fake').eq('robot_code', robotCode).eq('status', 'started')
    .not('company_id', 'is', null).order('started_at', { ascending: false }).limit(1);
  const q: any = data && data[0];
  if (!q || !q.started_at) return null;
  const age = Date.now() - new Date(q.started_at).getTime();
  if (!(age < 3 * 3600e3)) return null;
  const mq = { company_id: q.company_id, ref_id: q.ref_id, mode: q.mode ?? null };
  if (uipathFake() || q.fake) return mq;
  if (!q.job_id) return age < 2 * 60e3 ? mq : null;
  try {
    const j = await uipathJob(Number(q.job_id), await uipathToken());
    return JOB_ON.includes(j.state) ? mq : null;
  } catch { return null; }
}

// действующие фирмы по БИН; если их несколько — оставляем те, где подключён этот робот
async function byBin(bin: string, robotId: string): Promise<string[]> {
  const { data: c } = await db.from('companies').select('id').eq('bin', bin).is('archived_at', null);
  const ids = (c ?? []).map((x: any) => x.id);
  if (ids.length < 2) return ids;
  const { data: l } = await db.from('company_robots').select('company_id').eq('robot_id', robotId).eq('status', 'active').in('company_id', ids);
  const linked = (l ?? []).map((x: any) => x.company_id);
  return linked.length ? linked : ids;
}

// фирмы по company_id или БИН; пусто -> []
async function firmIds(p: Record<string, unknown>, robotId: string): Promise<string[] | null> {
  if (p.company_id) {
    const { data: c } = await db.from('companies').select('id').eq('id', String(p.company_id)).is('archived_at', null).maybeSingle();
    return c ? [c.id] : [];
  }
  const bin = String(p.bin ?? '').replace(/\D/g, '');
  if (bin.length !== 12) return null;
  return await byBin(bin, robotId);
}

// строка таблицы «Мои документы» (КН) → {form, period_key, status, kind, accepted, date, reg}
// столбцы ищем по названию, а если названий нет (Column-0…) — по содержимому
function parseKnDoc(r: any) {
  const vals: [string, string][] = Object.entries(r ?? {}).map(([k, v]) => [String(k), String(v ?? '').replace(/\s+/g, ' ').trim()]);
  const byKey = (re: RegExp, not?: RegExp) => vals.find(([k]) => re.test(k) && !(not && not.test(k)))?.[1] ?? '';
  const byVal = (re: RegExp) => vals.find(([, v]) => re.test(v))?.[1] ?? '';
  const name = byKey(/наимен/i) || byVal(/^\d{3}\.\d{2}\b/);
  const period = byKey(/период/i) || byVal(/(квартал|полугоди)/i) || '';
  const status = byKey(/^статус$/i) || byKey(/статус/i, /разнос/i) || byVal(/^(принят|не принят|отклон|в обработке|отозван)/i);
  const kind = byKey(/вид/i) || byVal(/^(первоначальная|очередная|дополнительная|ликвидационная|по уведомлению)/i);
  const reg = byKey(/рег/i);
  const ogdOrd = [...new Set((byKey(/огд/i).match(/\d{4}/g) ?? []))];   // порядок как в КН: первый — по месту нахождения, второй у ИП — по месту жительства
  const ogd = [...ogdOrd].sort();
  const dateS = byKey(/дата/i) || byVal(/^\d{2}\.\d{2}\.\d{4}/);
  const fm = name.match(/(\d{3}\.\d{2})/);
  let period_key = '';
  const y = period.match(/(\d{4})/)?.[1];
  if (y) {
    const q = period.match(/(\d)\s*квартал/i), h = period.match(/(\d)\s*полугоди/i);
    const MON = ['январ', 'феврал', 'март', 'апрел', 'ма', 'июн', 'июл', 'август', 'сентябр', 'октябр', 'ноябр', 'декабр'];
    const mw = period.toLowerCase().match(/([а-я]+)/)?.[1] ?? '';
    const mi = mw ? MON.findIndex((x) => (x === 'ма' ? /^ма[йя]$/.test(mw) : mw.startsWith(x))) : -1;
    const mn = mi >= 0 ? mi + 1 : +(period.match(/^\s*(\d{1,2})[.\/]\d{4}\s*$/)?.[1] ?? 0);
    period_key = q ? `${y}-Q${q[1]}` : h ? `${y}-H${h[1]}` : mn >= 1 && mn <= 12 ? `${y}-M${String(mn).padStart(2, '0')}`
      : (/^\s*(год\s*)?\d{4}\s*(год)?\s*$/i.test(period) ? `${y}-Y` : '');
  }
  const dm = dateS.match(/(\d{2})\.(\d{2})\.(\d{4})/);
  const accepted = /^принят/i.test(status) && /^(первоначальн|очередн)/i.test(kind);
  const title = name.replace(/^\s*\d{3}\.\d{2}\s*/, '').trim();
  return { form: fm ? fm[1] : '', title, period_key, status, kind, accepted, reg, ogd, ogdOrd, date: dm ? `${dm[3]}-${dm[2]}-${dm[1]}` : null, raw: r };
}

// v25: «Мой профиль» кабинета статистики → снимок. Робот шлёт как видит (подпись → значение); новые подписи не требуют правки робота —
// неизвестные остаются в raw. Подписи — по-русски или по-казахски.
function statPairs(raw: unknown): [string, string][] {
  let r: any = raw;
  if (typeof r === 'string') { try { r = JSON.parse(r); } catch { r = r.split(/\r?\n/).map((s: string) => s.match(/^\s*([^:]{2,120}):\s*(.*)$/)).filter(Boolean).map((m: any) => [m[1], m[2]]); } }
  const out: [string, string][] = [];
  const put = (l: unknown, v: unknown) => {
    const label = String(l ?? '').replace(/\s+/g, ' ').replace(/[:*]+\s*$/, '').trim().slice(0, 200);
    const value = (Array.isArray(v) ? v.map((x) => String(x ?? '')).join('\n') : String(v ?? '')).replace(/[ \t ]+/g, ' ').trim().slice(0, 2000);
    if (label && value) out.push([label, value]);
  };
  if (Array.isArray(r)) r.forEach((x: any) => Array.isArray(x) ? put(x[0], x[1]) : x && typeof x === 'object' ? put(x.label ?? x.name ?? x.key, x.value ?? x.text) : null);
  else if (r && typeof r === 'object') Object.entries(r).forEach(([k, v]) => put(k, v));
  return out.slice(0, 150);
}
// коды ОКЭД из текста: «47190 Прочая розничная…», «47.19.0 - …», несколько через ; или с новой строки → [[код, название], …]
function okedFrom(t: string): [string, string][] {
  const re = /(?<![\d.])(\d{2})\.?(\d)\.?(\d)\.?(\d)(?!\d)/g, hits: { code: string; at: number; end: number }[] = [];
  let m: RegExpExecArray | null;
  while ((m = re.exec(t))) hits.push({ code: m[1] + m[2] + m[3] + m[4], at: m.index, end: m.index + m[0].length });
  return hits.map((h, i) => [h.code, t.slice(h.end, i + 1 < hits.length ? hits[i + 1].at : undefined).replace(/^[\s.\-—–:)]+|[\s;,]+$/g, '').replace(/\s+/g, ' ').trim()]);
}
const statDate = (v: string) => { const d = v.match(/(\d{2})\.(\d{2})\.(\d{4})/); if (d) return `${d[3]}-${d[2]}-${d[1]}`; const i = v.match(/(\d{4})-(\d{2})-(\d{2})/); return i ? i[0] : ''; };
function statCard(pairs: [string, string][]) {
  // разбор не зависит от порядка подписей: у каждого поля — приоритет подписи, берётся значение с самым высоким
  // (БИН/ИИН организации ≠ «ИИН руководителя»; «Адрес по КАТО» — адрес, а не КАТО; «Почтовый адрес» — адрес, а не e-mail)
  const c: Record<string, any> = {}, pr: Record<string, number> = {}, main: [string, string][] = [], sec: [string, string][] = [];
  const set = (k: string, v: string, p = 1) => { if (v && (pr[k] ?? 0) < p) { c[k] = v.slice(0, 500); pr[k] = p; } };
  const PERSON = /(руковод|директор|басшы|фио|учредит|участник|физ|бухгалтер|контактн\S*\s*лиц)/;
  for (const [l0, v] of pairs) {
    const l = l0.toLowerCase().replace(/ё/g, 'е');
    const isAddr = /(адрес|мекен)/.test(l), isMail = /(e-?mail|email|электрон\S*\s*(почт|адрес)|эл\.\s*почт)/.test(l);
    if (/(втор|дополн|қосымша|қосалқы)/.test(l) && /(окэд|экқжж|вид|қызмет)/.test(l)) { sec.push(...okedFrom(v)); continue; }
    if (/(окэд|экқжж|вид.*деятельн|қызмет.*түр)/.test(l) && !isAddr) { main.push(...okedFrom(v)); continue; }
    if (/(^|[^а-яәіңғүұқөһ])(биин|бин|иин|бсн|жсн)([^а-яәіңғүұқөһ]|$)/.test(l) && !PERSON.test(l)) {
      const d = v.replace(/\D/g, ''); if (d.length === 12) set('bin', d, /биин|бин|бсн/.test(l) ? 2 : 1); continue;
    }
    if (isMail) { set('email', v); continue; }
    if (/телефон|^тел\b/.test(l)) { if (!PERSON.test(l) || !c.phone) set('phone', v, PERSON.test(l) ? 1 : 2); continue; }
    // «Контактное лицо ФИО» — не руководитель; «Контактное лицо ИИН», «ИИН руководителя» — только в raw
    if (/контактн\S*\s*лиц/.test(l)) { if (!/(иин|бин|жсн)/.test(l)) set('contact', v); continue; }
    // численность: «Среднегодовая списочная численность», «Фактическая численность» и то же «без учета филиалов»
    if (/численн/.test(l)) { set((/фактич/.test(l) ? 'staff_fact' : 'staff_avg') + (/без/.test(l) ? '_own' : ''), v); continue; }
    if (/(^|[^а-я])крп([^а-я]|$)|размерн|көлем/.test(l)) { set(/без/.test(l) ? 'krp_own' : 'krp', v, /^(код\s*)?крп$/.test(l.trim()) ? 2 : 1); continue; }
    if (/тип.*правов|правов.*единиц/.test(l)) { set('legal_type', v); continue; }
    if (/экономическ.*активн|^активност/.test(l)) { set('activity', v); continue; }
    if (isAddr) {
      if (/факт/.test(l)) set('addr_fact', v);
      else set('addr', v, /(юрид|заңды|место\s*нахожд|орналасқан)/.test(l) ? 4 : /^адрес$/.test(l.trim()) ? 3 : /като|әаоқ/.test(l) ? 2 : 1);
      continue;
    }
    if (/като|әаоқ/.test(l)) { set('kato', v, /^(код\s*)?като$/.test(l.trim()) ? 2 : 1); continue; }
    if (/кфс|форм.*собствен|меншік/.test(l)) { set('kfs', v); continue; }
    if (/ксэ|сектор/.test(l)) { set('kse', v); continue; }
    if (/копф|организац.*правов|ұйымдық.*құқықтық/.test(l)) { set('kopf', v); continue; }
    if (/дата.*регистр|тіркел.*күні/.test(l)) { set('reg_date', statDate(v), /перерегистр|қайта/.test(l) ? 1 : 2); continue; }
    if (/руковод|басшы|директор|фио/.test(l)) { if (!/(иин|бин|жсн)/.test(l)) set('director', v, /фио|аты/.test(l) || /^руководител/.test(l) ? 2 : 1); continue; }
    if (/наимен|атау/.test(l)) set(/каз|қаз/.test(l) ? 'name_kz' : 'name', v, /полн|толық/.test(l) ? 2 : 1);
  }
  // первый — основной; вторичные без повторов основного
  const seen = new Set<string>(), oked: [string, string][] = [];
  for (const o of [...main, ...sec]) if (!seen.has(o[0])) { seen.add(o[0]); oked.push(o); }
  if (oked.length) c.oked = oked.slice(0, 60);
  return c;
}

// реквизиты от робота: в какие фирмы можно писать. Фирма по БИН/company_id; БИН/ИИН в профиле сайта = фирма (иначе открыт чужой кабинет);
// робот подключён и готов; с run_id — только фирмы задания, без run_id при «↻ Обновить сейчас» — только фирма заявки (запуск из фирмы — только эта фирма).
// Возвращает список фирм или готовый ответ роботу.
async function reqFirms(p: Record<string, unknown>, robot: any, robotCode: string, cardBin: string | undefined, site: string, find?: (bins: string[]) => string | undefined): Promise<{ ids: string[]; bin: string } | { res: Response }> {
  const ids0 = await firmIds(p, robot.id);
  if (ids0 === null) return { res: json({ ok: true, updated: 0, note: 'БИН/ИИН не из 12 цифр — пропущено' }) };
  if (!ids0.length) return { res: json({ ok: true, updated: 0, note: 'Этой фирмы нет в кабинете — пропущено' }) };
  const { data: own } = await db.from('companies').select('id,bin').in('id', ids0);
  const binOf = (id: string) => String((own ?? []).find((x: any) => x.id === id)?.bin ?? '').replace(/\D/g, '');
  let bin = cardBin;
  if (!bin && find) bin = find([...new Set(ids0.map(binOf))].filter((b) => b.length === 12));
  // нет БИН/ИИН в профиле — не знаем, чей кабинет открыт: ничего не пишем
  if (!bin) return { res: json({ ok: true, updated: 0, note: 'В профиле не найден БИН/ИИН — пропущено' }) };
  if (ids0.some((id) => binOf(id) !== bin)) return { res: json({ ok: false, error: 'БИН/ИИН в профиле ' + site + ' (' + bin + ') не совпадает с фирмой — не записано' }, 409) };
  let ids = (await activeCompanies(robot.id, ids0)).map((c) => c.company_id);
  if (!ids.length) return { res: json({ ok: true, updated: 0, note: 'Робот «' + robot.name + '» у этой фирмы не подключён или не готов к работе — пропущено' }) };
  if (p.run_id) {
    const { data: run } = await db.from('robot_runs').select('company_ids').eq('id', String(p.run_id)).eq('robot_id', robot.id).maybeSingle();
    if (!run) return { res: json({ ok: false, error: 'Задание не найдено — не записано' }, 404) };
    ids = ids.filter((id) => (run.company_ids ?? []).includes(id));
    if (!ids.length) return { res: json({ ok: false, error: 'Фирма не из этого задания (запуск из фирмы — только эта фирма) — не записано' }, 409) };
  } else {
    const mq = await manualQueue(robotCode);
    if (mq) { ids = ids.filter((id) => id === mq.company_id); if (!ids.length) return { res: json({ ok: false, error: 'Сейчас идёт обновление другой фирмы (запуск из фирмы — только эта фирма) — не записано' }, 409) }; }
  }
  return { ids, bin };
}

// v29: последнее состояние пункта проверки «Мониторинга КН» (public.kn_points) — для чипов на странице робота.
// Ошибку записи не роняем: пункт — только показ; вернёт текст ошибки или null.
async function knPoint(company: string, step: string, status: string, note: string | null = null): Promise<string | null> {
  const { error } = await db.rpc('kn_point', { p_company: company, p_step: step, p_status: status, p_note: note });
  return error ? error.message : null;
}

// конец периода и предыдущий период по ключу '2026-Q3' / '2026-H1' / '2025-Y'
function periodEnd(k: string): string {
  const m = k.match(/^(\d{4})-(M|Q|H|Y)(\d{0,2})$/); if (!m) return '';
  const y = +m[1], n = +(m[3] || 0);
  const mon = m[2] === 'M' ? n : m[2] === 'Q' ? n * 3 : m[2] === 'H' ? n * 6 : 12;
  return new Date(Date.UTC(y, mon, 0)).toISOString().slice(0, 10);
}
function prevKey(k: string): string {
  const m = k.match(/^(\d{4})-(M|Q|H|Y)(\d{0,2})$/); if (!m) return '';
  const y = +m[1], n = +(m[3] || 0);
  if (m[2] === 'M') return n > 1 ? `${y}-M${String(n - 1).padStart(2, '0')}` : `${y - 1}-M12`;
  if (m[2] === 'Q') return n > 1 ? `${y}-Q${n - 1}` : `${y - 1}-Q4`;
  if (m[2] === 'H') return n > 1 ? `${y}-H1` : `${y - 1}-H2`;
  return `${y - 1}-Y`;
}

Deno.serve(async (req) => {
  try {
    if (req.method !== 'POST') return json({ ok: false, error: 'Используйте POST' }, 405);
    const key = req.headers.get('x-robot-key') ?? '';
    if (!key.startsWith('esep_')) return json({ ok: false, error: 'Нет ключа x-robot-key' }, 401);
    // 08.12.2026: вид ключа — 'robot' (роботы, задания компьютера ESEP) или 'inbox' (только почтовый ящик ЭЦП, решение Жанны)
    const { data: scope } = await db.rpc('robot_api_key_scope', { p_key: key });
    if (!scope) return json({ ok: false, error: 'Ключ не подходит или отозван' }, 401);

    let p: Record<string, unknown>;
    try { p = await req.json(); } catch { return json({ ok: false, error: 'Тело запроса должно быть JSON' }, 400); }
    // вид ключа = вид действия: inbox_* / out_* — ключ ящика, backup_* — ключ копий хранилища (10.12.2026), остальное — ключ робота
    const need = keyNeed(p.action);
    if (scope !== need) return json({ ok: false, error: keyRefuse(need, String(scope)) }, 403);

    // 10.12.2026: копия хранилища — только компьютер ESEP (ops/esep-pc/vault-backup.ps1), ключ вида 'backup'.
    // Имя выбирает сервер: последняя удачная копия; ссылка — только на чтение, 10 минут; в журнал — имя и размер, без ссылки.
    if (p.action === 'backup_latest') {
      const { data, error } = await db.rpc('backup_latest');
      if (error) return json({ ok: false, error: error.message }, 500);
      const name = backupName(data?.name);
      if (!name) { console.log('robot-api backup_latest none'); return json({ ok: true, none: true }); }
      const { data: su, error: se } = await db.storage.from(BACKUP_BUCKET).createSignedUrl('vault/' + name, BACKUP_LINK_SEC);
      const path = signPath(su?.signedUrl);
      if (se || !path) { console.log('robot-api backup_latest no file', name, (se?.message ?? '').slice(0, 200)); return json({ ok: false, error: 'Копии ' + name + ' нет в хранилище файлов' }, 500); }
      console.log('robot-api backup_latest', name, data.size);
      return json({ ok: true, name, size: data.size, sha256: data.sha256, kid: data.kid, at: data.at, path, expires_in: BACKUP_LINK_SEC });
    }
    if (p.action === 'backup_report') {
      const r = backupReport(p);
      const { error } = await db.rpc('backup_pc_report', { p_name: r.name, p_sha256: r.sha256, p_size: r.size, p_ok: r.ok, p_kept: r.kept, p_error: r.error, p_skip: r.skip });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api backup_report', r.name ?? '', r.ok ? (r.skip ? 'skip' : 'ok') : 'error', r.kept ?? '');
      return json({ ok: true });
    }

    // 06.12.2026: хранилище паролей ЭЦП — список действующих фирм (только БИН и название); не робот, поле robot не нужно
    if (p.action === 'vault_firms') {
      const { data: cs, error } = await db.from('companies').select('name,bin,archived_at').is('archived_at', null).range(0, 9999);
      if (error) return json({ ok: false, error: error.message }, 500);
      const firms = vaultFirms(cs ?? []);
      console.log('robot-api vault_firms', firms.length);
      return json({ ok: true, count: firms.length, firms });
    }
    // 08.12.2026: у каких фирм ключ ЭЦП есть в хранилище (vault-sync.ps1) — только БИН; не робот, поле robot не нужно
    if (p.action === 'vault_report') {
      const bins = vaultBins(p.bins);
      if (!bins) return json({ ok: false, error: 'bins — список БИН' }, 400);
      const { data, error } = await db.rpc('vault_report', { p_bins: bins });
      if (error) return json({ ok: false, error: error.message }, 500);
      // 09.12.2026: сколько ключей ещё вне папки ключей компьютера ESEP — только число; кривое — не сохраняем, отчёт не роняем
      const left = vaultLeft(p.yandex);
      if (left !== null) { const { error: le } = await db.rpc('vault_report_left', { p_left: left }); if (le) console.log('robot-api vault_report_left error', le.message.slice(0, 200)); }
      // 10.12.2026: сколько действующих ключей ЭЦП не удалось положить вложением в запись фирмы — только число («Управление» → «Ошибки»)
      const nocopy = vaultLeft(p.nocopy);
      if (nocopy !== null) { const { error: ne } = await db.rpc('vault_report_nocopy', { p_n: nocopy }); if (ne) console.log('robot-api vault_report_nocopy error', ne.message.slice(0, 200)); }
      console.log('robot-api vault_report', bins.length, data?.marked ?? '', left ?? '');
      return json({ ok: true, count: bins.length, marked: data?.marked ?? 0 });
    }
    // 08.12.2026: почтовый ящик ЭЦП и паролей порталов — только компьютер ESEP (ops/esep-pc/vault-inbox.ps1); не робот, поле robot не нужно.
    // Конверт сервер не расшифровывает; в журнал функции — только id, вид и код результата, без содержимого.
    if (p.action === 'inbox_take') {
      const { data, error } = await db.rpc('inbox_take', { p_limit: Math.max(1, Math.min(100, Number(p.limit) || 20)) });
      if (error) return json({ ok: false, error: error.message }, 500);
      const items = Array.isArray(data) ? data : [];
      console.log('robot-api inbox_take', items.length);
      return json({ ok: true, count: items.length, items });
    }
    if (p.action === 'inbox_done') {
      const id = String(p.id ?? '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ ok: false, error: 'Нужен id конверта' }, 400);
      const { data, error } = await db.rpc('inbox_done', { p_id: id, p_file: inboxFile(p.file) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api inbox_done', id, data?.kind ?? '', data?.ok ?? '');
      if (data?.ok && data.kind === 'ecp') {   // принят новый / заменён ключ или ГОСТ-ключ ждёт проверки (pending)
        // служебное сообщение администратору; на тесте нет TELEGRAM_BOT_TOKEN — только запись о попытке в журнал функции
        try {
          const firm = await firmRef(db, String(data.company_id));
          const r = await tgAdminSend(db, inboxAdminText(data, firm), 'f-' + data.company_id + '/team');
          console.log('robot-api inbox_done tg_admin', r.sent, r.errors.join('; ').slice(0, 200));
        } catch (e) { console.log('robot-api inbox_done tg_admin error', String((e as Error).message || e).slice(0, 200)); }
      }
      return json(data ?? { ok: false });
    }
    if (p.action === 'inbox_error') {
      const id = String(p.id ?? '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ ok: false, error: 'Нужен id конверта' }, 400);
      const code = inboxCode(p.code);
      const { data, error } = await db.rpc('inbox_error', { p_id: id, p_code: code, p_text: String(p.text ?? '').slice(0, 500) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api inbox_error', id, code, data?.final ?? '');
      return json(data ?? { ok: false });
    }
    // 10.12.2026: выдача утерянных ключей и паролей владельцу — только компьютер ESEP (vault-outbox.ps1); в журнал — id, вид, код, без содержимого
    if (p.action === 'out_take') {
      const { data, error } = await db.rpc('secret_out_take', { p_limit: Math.max(1, Math.min(50, Number(p.limit) || 10)) });
      if (error) return json({ ok: false, error: error.message }, 500);
      const items = Array.isArray(data) ? data : [];
      console.log('robot-api out_take', items.length);
      return json({ ok: true, count: items.length, items });
    }
    if (p.action === 'out_done') {
      const id = String(p.id ?? '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ ok: false, error: 'Нужен id заявки' }, 400);
      const env = outEnv(p.env);
      if (!env) return json({ ok: false, error: 'Конверт неверного вида или слишком большой' }, 400);
      const { data, error } = await db.rpc('secret_out_done', { p_id: id, p_env: env, p_meta: outMeta(p.meta) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api out_done', id, data?.kind ?? '', data?.ok ?? '');
      return json(data ?? { ok: false });
    }
    if (p.action === 'out_error') {
      const id = String(p.id ?? '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ ok: false, error: 'Нужен id заявки' }, 400);
      const code = outCode(p.code);
      const { data, error } = await db.rpc('secret_out_error', { p_id: id, p_code: code, p_text: String(p.text ?? '').slice(0, 500) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api out_error', id, code, data?.final ?? '');
      return json(data ?? { ok: false });
    }
    // 10.12.2026: копия пароля «Робота» 1С в хранилище — только компьютер ESEP (vault-inbox.ps1); в журнал — id, код и число, без содержимого
    if (p.action === 'onec_vault_take') {
      const { data, error } = await db.rpc('onec_vault_take', { p_limit: Math.max(1, Math.min(100, Number(p.limit) || 20)) });
      if (error) return json({ ok: false, error: error.message }, 500);
      const items = Array.isArray(data) ? data : [];
      console.log('robot-api onec_vault_take', items.length);
      return json({ ok: true, count: items.length, items });
    }
    if (p.action === 'onec_vault_done') {
      const id = String(p.id ?? '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ ok: false, error: 'Нужен id конверта' }, 400);
      const { data, error } = await db.rpc('onec_vault_done', { p_id: id });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api onec_vault_done', id, data?.ok ?? '');
      return json(data ?? { ok: false });
    }
    if (p.action === 'onec_vault_error') {
      const id = String(p.id ?? '');
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ ok: false, error: 'Нужен id конверта' }, 400);
      const code = inboxCode(p.code);
      const { data, error } = await db.rpc('onec_vault_error', { p_id: id, p_code: code, p_text: String(p.text ?? '').slice(0, 500) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api onec_vault_error', id, code, data?.final ?? '');
      return json(data ?? { ok: false });
    }
    // 08.12.2026 22:57: ключи прежней схемы, прочитанные браузером, — компьютер ESEP переключает сам (vault-inbox.ps1, ключ почтового ящика)
    if (p.action === 'inbox_gost_list') {
      const { data, error } = await db.rpc('inbox_gost_list');
      if (error) return json({ ok: false, error: error.message }, 500);
      const items = Array.isArray(data) ? data : [];
      console.log('robot-api inbox_gost_list', items.length);
      return json({ ok: true, count: items.length, items });
    }
    if (p.action === 'inbox_gost_done') {
      const bin = String(p.bin ?? '').replace(/\D/g, '');
      if (bin.length !== 12) return json({ ok: false, error: 'Нужен bin — 12 цифр' }, 400);
      const { data: list, error: le } = await db.rpc('inbox_gost_list');
      if (le) return json({ ok: false, error: le.message }, 500);
      const firm = (Array.isArray(list) ? list : []).find((x: any) => String(x.bin ?? '').replace(/\D/g, '') === bin);
      // фирмы нет в списке — уже переключено (повтор) или загружен новый ключ: ничего не делаем
      if (!firm) return json({ ok: true, already: true, note: 'Фирма не ждёт переключения ключа — пропущено' });
      const file = gostCert(firm.cert);
      const today = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
      const v = gostVerdict(bin, 'ok', file, today);
      // сертификат в кабинете не подошёл (владелец, срок) — не переключаем, остаётся ручной путь администратора
      if (!v.ok) return json({ ok: false, error: 'Ключ не переключён: ' + (v.text || v.code) });
      const { data, error } = await db.rpc('gost_checked', { p_company: firm.company_id, p_ok: true, p_file: file, p_code: null, p_text: null });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api inbox_gost_done', firm.short_no ?? '', data?.result ?? '', data?.code ?? '');
      if (data?.result === 'ok') {
        try {
          const r = await tgAdminSend(db, inboxGostText(data, await firmRef(db, String(firm.company_id))), 'f-' + firm.company_id + '/team');
          console.log('robot-api inbox_gost_done tg_admin', r.sent, r.errors.join('; ').slice(0, 200));
        } catch (e) { console.log('robot-api inbox_gost_done tg_admin error', String((e as Error).message || e).slice(0, 200)); }
      }
      return json(data ?? { ok: false });
    }
    if (p.action === 'inbox_gost_skip') {
      const bin = String(p.bin ?? '').replace(/\D/g, '');
      if (bin.length !== 12) return json({ ok: false, error: 'Нужен bin — 12 цифр' }, 400);
      const { data: list, error: le } = await db.rpc('inbox_gost_list');
      if (le) return json({ ok: false, error: le.message }, 500);
      const firm = (Array.isArray(list) ? list : []).find((x: any) => String(x.bin ?? '').replace(/\D/g, '') === bin);
      if (!firm) return json({ ok: true, already: true, note: 'Фирма не ждёт переключения ключа — пропущено' });
      const text = inboxGostSkipText(gostCode(p.code), String(p.text ?? ''));
      const { data, error } = await db.rpc('inbox_gost_skip', { p_company: firm.company_id, p_text: text });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api inbox_gost_skip', firm.short_no ?? '', gostCode(p.code), data?.task ?? '');
      return json(data ?? { ok: false });
    }
    // 09.12.2026: автопроверка ГОСТ-ключа ЭЦП — компьютер ESEP (служебное, как vault_firms; поле robot не нужно)
    if (p.action === 'gost_list') {
      const { data, error } = await db.rpc('gost_check_list');
      if (error) return json({ ok: false, error: error.message }, 500);
      const items = Array.isArray(data) ? data : [];
      console.log('robot-api gost_list', items.length);
      return json({ ok: true, count: items.length, items });
    }
    if (p.action === 'gost_checked') {
      const bin = String(p.bin ?? '').replace(/\D/g, '');
      if (bin.length !== 12) return json({ ok: false, error: 'Нужен bin — 12 цифр' }, 400);
      const { data: list, error: le } = await db.rpc('gost_check_list');
      if (le) return json({ ok: false, error: le.message }, 500);
      const firm = (Array.isArray(list) ? list : []).find((x: any) => String(x.bin ?? '').replace(/\D/g, '') === bin);
      // фирмы нет на проверке — итог уже записан (повтор) или ключ заменён новой загрузкой: ничего не делаем
      if (!firm) return json({ ok: true, already: true, note: 'Фирма не на проверке ГОСТ-ключа — пропущено' });
      const file = gostCert(p.cert);
      const today = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
      const v = gostVerdict(bin, p.result, file, today);
      const { data, error } = await db.rpc('gost_checked', { p_company: firm.company_id, p_ok: v.ok, p_file: file, p_code: v.ok ? null : v.code,
        p_text: (v.text || String(p.text ?? '')).slice(0, 300) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api gost_checked', firm.short_no ?? '', data?.result ?? '', data?.code ?? '');
      const t = data ? gostAdminText(data, '') : '';
      if (t) {
        // служебное сообщение администратору; на тесте нет TELEGRAM_BOT_TOKEN — только запись о попытке в журнал функции
        try {
          const r = await tgAdminSend(db, (await firmRef(db, String(firm.company_id))) + t, 'f-' + firm.company_id + '/team');
          console.log('robot-api gost_checked tg_admin', r.sent, r.errors.join('; ').slice(0, 200));
        } catch (e) { console.log('robot-api gost_checked tg_admin error', String((e as Error).message || e).slice(0, 200)); }
      }
      return json(data ?? { ok: false });
    }
    // 11.12.2026: даты запрета изменения — сайт переключает по просьбе робота «Диагностика поступлений и реализаций»
    if (p.action === 'daty_off' || p.action === 'daty_restore') {
      let base = '';
      try { base = onecBase(String(p.onec_url ?? '')); } catch (e) { return json({ ok: false, code: 'bad_url', error: (e as Error).message }, 400); }
      // только база действующей фирмы кабинета: ключом робота нельзя трогать чужие адреса
      const { data: cs, error: ce } = await db.from('companies').select('onec_url').not('onec_url', 'is', null).is('archived_at', null).range(0, 9999);
      if (ce) return json({ ok: false, code: 'db', error: ce.message }, 500);
      if (!(cs ?? []).some((c: any) => { try { return onecBase(String(c.onec_url)) === base; } catch { return false; } })) {
        return json({ ok: false, code: 'unknown_base', error: 'Этой 1С нет у действующих фирм кабинета — даты запрета не трогаю' }, 404);
      }
      // имя хоста не должно вести во внутреннюю сеть (как кнопка проверки и подключение 1С)
      try { await onecHostPublic(base); } catch (e) { return json({ ok: false, code: 'bad_url', error: (e as Error).message }, 400); }
      const run = String(p.run ?? '').replace(/[^\w.:-]/g, '').slice(0, 100);
      const host = new URL(base).host;
      const { error: se } = await db.rpc('daty_seen', { p_run: run });
      if (se) console.log('robot-api daty_seen error', se.message.slice(0, 200));
      if (p.action === 'daty_off') {
        try {
          const r = await datyOff(db, base, run);
          console.log('robot-api daty_off', host, r.changed ? 'off' : 'nothing', run);
          return json(r);
        } catch (e) {
          console.log('robot-api daty_off error', host, String((e as Error).message).slice(0, 300));
          return json({ ok: false, code: (e as any).code || 'error', error: String((e as Error).message || e) });
        }
      }
      const r = await datyRestore(db, base);
      console.log('robot-api daty_restore', host, r.ok ? (r.nothing ? 'nothing' : 'restored') : 'error', run);
      return json(r);
    }
    // 11.12.2026: пароль ИС ЭСФ в 1С пишет компьютер ESEP (ops/esep-pc/esf-pass-sync.ps1, карточка 2026-12-11-profil-is-esf).
    // esf_pass_list — фирмы, где обработка создала пользователя ИС ЭСФ «Робот»: БИН, база, ИИН (найти пользователя ИС ЭСФ). Паролей сервер не знает.
    // В журнал — только число и коды, без ИИН.
    if (p.action === 'esf_pass_list') {
      const { data, error } = await db.rpc('esf_pass_list');
      if (error) return json({ ok: false, error: error.message }, 500);
      const items = Array.isArray(data) ? data : [];
      console.log('robot-api esf_pass_list', items.length);
      return json({ ok: true, count: items.length, items });
    }
    // итог по фирме: ok / no_pass / no_user / no_robot_pass / error и причина (до 200 знаков). Пароль в запросе — отказ.
    if (p.action === 'esf_pass_report') {
      if (Object.keys(p).some((k) => /pass(word)?$|парол/i.test(k) && k !== 'action')) return json({ ok: false, error: 'Пароль серверу не передаётся' }, 400);
      const bin = String(p.bin ?? '').replace(/\D/g, '');
      if (bin.length !== 12) return json({ ok: false, error: 'Нужен bin — 12 цифр' }, 400);
      const st = String(p.st ?? '');
      if (!['ok', 'no_pass', 'no_user', 'no_robot_pass', 'error'].includes(st)) return json({ ok: false, error: 'st: ok / no_pass / no_user / no_robot_pass / error' }, 400);
      const { data, error } = await db.rpc('esf_pass_report', { p_bin: bin, p_st: st, p_text: String(p.text ?? '').replace(/[\x00-\x1f\x7f]/g, ' ').slice(0, 200) });
      if (error) return json({ ok: false, error: error.message }, 500);
      console.log('robot-api esf_pass_report', bin, st, data?.updated ?? '');
      return json(data ?? { ok: false });
    }

    const robotCode = String(p.robot ?? '');
    const { data: robot } = await db.from('robots').select('id,name,executor,paused_at').eq('code', robotCode).maybeSingle();
    if (!robot) return json({ ok: false, error: 'Неизвестный робот: ' + robotCode }, 400);
    // пауза администратора ESEP («Управление → Роботы и функции»): заданий и фирм не отдаём, подключения фирм не трогаем
    if (robot.paused_at && (p.action === 'run_take' || p.action === 'jobs' || p.action === 'firms')) {
      return json({ ok: true, robot: robotCode, run_id: null, check_date: lastDayPrevMonth(), source: 'paused', count: 0, companies: [], jobs: [], firms: [], note: 'Робот временно недоступен (пауза администратора ESEP)' });
    }
    console.log('robot-api', p.action, robotCode, p.run_id ?? '', p.company_id ?? p.bin ?? '');

    // робот переехал на сервер кабинета: UiPath больше не берёт его задания и не создаёт плановые
    if (robot.executor === 'server' && (p.action === 'run_take' || p.action === 'jobs')) {
      return json({ ok: true, run_id: null, check_date: lastDayPrevMonth(), source: 'schedule', count: 0, companies: [], jobs: [], note: 'Робот работает на сервере кабинета — UiPath для него больше не нужен' });
    }

    // 02.12.2026: firms {robot} -> [{bin,name,onec_url}] — фирмы, где робот подключён и готов. Из файла паролей на компьютере
    // робот берёт только ЭЦП и пароль ЭЦП (по БИН), наименование и адрес 1С — отсюда (решение Жанны 02.12.2026).
    // Chat ID клиента роботу больше не отдаётся: UiPath в Telegram не пишет, уведомления отправляет только сайт — по согласию клиента (решение Жанны 04.12.2026)
    if (p.action === 'firms') {
      // v24: «↻ Обновить сейчас» по одной фирме — процесс UiPath берёт фирмы через firms, а не run_take:
      // заявка очереди на компьютере (started) → только её фирма; у «Статистики» — фирмы задания robot_runs (ref_id), оно → running (05.12.2026)
      let only: string[] | undefined;
      const mq = await manualQueue(robotCode);
      if (mq) {
        only = [mq.company_id];
        if (robotCode === 'statistics' && mq.ref_id) {
          const { data: run } = await db.from('robot_runs').select('id,company_ids,started_at').eq('id', mq.ref_id).eq('robot_id', robot.id)
            .in('status', ['queued', 'running']).maybeSingle();
          if (run && Array.isArray(run.company_ids) && run.company_ids.length) {
            only = run.company_ids;
            await db.from('robot_runs').update({ status: 'running', started_at: run.started_at ?? new Date().toISOString() }).eq('id', run.id);
          }
        }
      }
      const act = await activeCompanies(robot.id, only);
      const ids = act.map((c: any) => c.company_id);
      const { data: cs } = ids.length ? await db.from('companies').select('id,name,bin,onec_url').in('id', ids) : { data: [] as any[] };
      const reqOnly = statReqOnly(robotCode, mq);
      const firms = (cs ?? []).map((c: any) => ({ bin: String(c.bin ?? '').replace(/\D/g, ''), name: shortForms(String(c.name ?? '').trim()), onec_url: c.onec_url ?? '',
        only_requisites: reqOnly }))
        .filter((f: any) => f.bin.length === 12);
      return json({ ok: true, robot: robotCode, mode: mq && mq.mode === 'requisites' ? 'requisites' : 'full', count: firms.length, firms });
    }

    if (p.action === 'jobs') {
      // v24: запуск из фирмы — только фирма заявки
      const mq = await manualQueue(robotCode);
      const reqOnly = statReqOnly(robotCode, mq);
      const jobs = (await activeCompanies(robot.id, mq ? [mq.company_id] : undefined)).map((c) => ({ ...c, only_requisites: reqOnly }));
      return json({ ok: true, robot: robotCode, mode: mq && mq.mode === 'requisites' ? 'requisites' : 'full', count: jobs.length, jobs });
    }

    if (p.action === 'run_take') {
      // v21: роботы на Apps Script (Kaspi) по своему расписанию работают сами — плановое задание в кабинете не создаём
      // и чужое задание из очереди не отдаём; задание получают только по номеру (кнопка «Запустить» → doPost)
      if (robot.executor === 'apps_script' && !p.run_id) {
        return json({ ok: true, run_id: null, source: 'schedule', count: 0, companies: [], note: 'Плановый запуск идёт по расписанию скрипта — задание в кабинете не создаётся' });
      }
      let run: any = null, reqOnly = false;
      if (p.run_id) {
        const { data } = await db.from('robot_runs').select('*').eq('id', String(p.run_id)).eq('robot_id', robot.id).maybeSingle();
        if (!data) return json({ ok: false, error: 'Задание не найдено' }, 404);
        run = data;
      } else {
        // v24: на компьютере заявка «↻ Обновить сейчас» — сначала её задание, а не самое старое в очереди
        const mq = await manualQueue(robotCode);
        if (mq && mq.ref_id) {
          const { data } = await db.from('robot_runs').select('*').eq('id', mq.ref_id).eq('robot_id', robot.id).in('status', ['queued', 'running']).maybeSingle();
          run = data;
          reqOnly = !!run && statReqOnly(robotCode, mq);
        }
        if (!run) {
          const { data } = await db.from('robot_runs').select('*').eq('robot_id', robot.id).eq('status', 'queued').order('created_at').limit(1);
          run = data && data[0];
        }
      }
      if (!run) {
        const all = await activeCompanies(robot.id);
        if (!all.length) return json({ ok: true, run_id: null, check_date: lastDayPrevMonth(), source: 'schedule', count: 0, companies: [] });
        const { data, error } = await db.from('robot_runs').insert({
          robot_id: robot.id, company_ids: all.map((c) => c.company_id), check_date: lastDayPrevMonth(), source: 'schedule', requested_by: null,
        }).select('*').single();
        if (error) return json({ ok: false, error: error.message }, 500);
        run = data;
      }
      await db.from('robot_runs').update({ status: 'running', started_at: new Date().toISOString() }).eq('id', run.id);
      // v30: задание заявки «только реквизиты» (и по номеру — если это оно и заявка сейчас на компьютере)
      if (!reqOnly && p.run_id && robotCode === 'statistics') { const mq = await manualQueue(robotCode); reqOnly = !!mq && mq.ref_id === run.id && statReqOnly(robotCode, mq); }
      const companies = (await activeCompanies(robot.id, run.company_ids)).map((c) => ({ ...c, only_requisites: reqOnly }));
      return json({ ok: true, run_id: run.id, check_date: run.check_date, source: run.source, mode: reqOnly ? 'requisites' : 'full', count: companies.length, companies });
    }

    if (p.action === 'run_finish') {
      const status = p.status === 'error' ? 'error' : 'done';
      const { error } = await db.from('robot_runs').update({ status, finished_at: new Date().toISOString(), note: p.note ? String(p.note).slice(0, 2000) : null })
        .eq('id', String(p.run_id ?? '')).eq('robot_id', robot.id);
      if (error) return json({ ok: false, error: error.message }, 500);
      return json({ ok: true });
    }

    if (p.action === 'event') {
      const title = shortForms(String(p.title ?? '').trim());
      if (!title) return json({ ok: false, error: 'Нужен title' }, 400);
      const severity = ['info', 'warning', 'critical'].includes(String(p.severity)) ? String(p.severity) : 'info';
      let companyId = p.company_id ? String(p.company_id) : null;
      if (!companyId && p.bin) {
        const c = await byBin(String(p.bin).replace(/\D/g, ''), robot.id);
        if (c.length !== 1) return json({ ok: false, error: c.length > 1 ? 'Несколько фирм с этим БИН — передайте company_id' : 'Фирма с этим БИН не найдена (или в архиве)' }, 404);
        companyId = c[0];
      }
      if (!companyId) return json({ ok: false, error: 'Нужен bin или company_id' }, 400);
      const { data: firm } = await db.from('companies').select('archived_at').eq('id', companyId).maybeSingle();
      if (!firm || firm.archived_at) return json({ ok: false, error: 'Фирма в архиве — отчёт не принят' }, 409);
      const { data: link } = await db.from('company_robots').select('status').eq('company_id', companyId).eq('robot_id', robot.id).maybeSingle();
      if (!link || link.status !== 'active') return json({ ok: false, error: 'Робот не подключён к этой фирме или ещё не готов к работе' }, 409);
      const fileUrl = typeof p.file_url === 'string' && /^https:\/\//.test(p.file_url) ? p.file_url : null;
      let details: unknown = null;
      if (p.table && typeof p.table === 'object') {
        if (JSON.stringify(p.table).length > 500_000) return json({ ok: false, error: 'Таблица больше 500 КБ' }, 413);
        details = shortDeep(p.table);
      }
      const quiet = p.quiet === true || p.quiet === 'true';
      // «⚙️ Техническая информация» (время цикла, число запросов) — служебное: клиенту в отчёте и в Telegram не показываем, храним в event_tech — видит только администратор ESEP (05.12.2026)
      let body = p.body ? shortForms(String(p.body)) : '', tech = '';
      // блок — от заголовка до пустой строки: дальше могут идти «ПРОБЛЕМЫ» и другое для клиента
      { const m = body.match(/\n*[ \t]*(?:⚙️|⚙)?[ \t]*Техническая информация[^\n]*(?:\n(?![ \t]*\n)[^\n]*)*/u);
        if (m && m.index !== undefined) { tech = m[0].trim(); body = (body.slice(0, m.index).trimEnd() + '\n\n' + body.slice(m.index + m[0].length).trim()).trim(); } }
      const { data: ev, error } = await db.from('events').insert({
        company_id: companyId, robot_id: robot.id, title: title.slice(0, 300),
        body: body ? body.slice(0, 8000) : null, severity, file_url: fileUrl, status: quiet ? 'done' : 'new',
        ...(quiet ? { done_at: new Date().toISOString() } : {}),
        run_id: p.run_id ? String(p.run_id) : null, details,
      }).select('id').single();
      if (error) return json({ ok: false, error: error.message }, 500);
      if (tech) await db.from('event_tech').insert({ event_id: ev.id, company_id: companyId, robot_id: robot.id, tech: tech.slice(0, 4000) });
      return json({ ok: true, event_id: ev.id, quiet });
    }

    if (p.action === 'status') {
      const k = String(p.key ?? '').trim().toLowerCase();
      if (!/^[a-z0-9_]{1,40}$/.test(k)) return json({ ok: false, error: 'key: латиница, цифры и _, до 40 символов' }, 400);
      const label = shortForms(String(p.label ?? '').trim()).slice(0, 200);
      if (!label) return json({ ok: false, error: 'Нужен label' }, 400);
      const ids = await firmIds(p, robot.id);
      if (ids === null) return json({ ok: true, updated: 0, note: 'БИН/ИИН не из 12 цифр — пропущено' });
      if (!ids.length) return json({ ok: true, updated: 0, note: 'Этой фирмы нет в кабинете — пропущено' });
      const at = p.at && !isNaN(Date.parse(String(p.at))) ? new Date(String(p.at)).toISOString() : new Date().toISOString();
      const { error } = await db.from('robot_status').upsert(ids.map((id) => ({ company_id: id, robot_id: robot.id, key: k, label, at })), { onConflict: 'company_id,robot_id,key' });
      if (error) return json({ ok: false, error: error.message }, 500);
      return json({ ok: true, updated: ids.length });
    }

    if (p.action === 'eds') {
      const v = String(p.valid_until ?? '').trim();
      if (!/^\d{4}-\d{2}-\d{2}$/.test(v) || isNaN(Date.parse(v))) return json({ ok: true, updated: 0, note: 'Дата ЭЦП не распознана (нужно yyyy-mm-dd) — пропущено' });
      const ids = await firmIds(p, robot.id);
      if (ids === null) return json({ ok: true, updated: 0, note: 'БИН/ИИН не из 12 цифр — пропущено' });
      if (!ids.length) return json({ ok: true, updated: 0, note: 'Этой фирмы нет в кабинете — пропущено' });
      // 09.12.2026: у фирмы с принятым кабинетным ключом ЭЦП (firm_secrets.ecp ok со сроком) срок ЭЦП — по нему; робот пока входит
      // по прежнему ключу — его срок только для сведения (eds_robot_until), eds_valid_until не трогаем (в базе ещё триггер companies_eds_cabinet_key)
      const now = new Date().toISOString();
      const { data: kc } = await db.from('firm_secrets').select('company_id,file').eq('kind', 'ecp').eq('status', 'ok').in('company_id', ids);
      const keyed = new Set((kc ?? []).filter((x: any) => /^\d{4}-\d{2}-\d{2}$/.test(String(x.file?.valid_to ?? ''))).map((x: any) => x.company_id));
      const rest = ids.filter((id) => !keyed.has(id));
      if (rest.length) {
        const { error } = await db.from('companies').update({ eds_valid_until: v, eds_checked_at: now }).in('id', rest);
        if (error) return json({ ok: false, error: error.message }, 500);
      }
      const { error: er2 } = await db.from('companies').update({ eds_robot_until: v, eds_robot_at: now }).in('id', ids);
      if (er2) console.error('eds_robot_until:', er2.message);
      return json({ ok: true, updated: rest.length, ...(keyed.size ? { cabinet_key: keyed.size, note: 'Срок ЭЦП — по ключу, загруженному в кабинет; срок робота записан для сведения' } : {}) });
    }

    // v25: «Мой профиль» кабинета статистики → снимок companies.stat_card; пустое в «Реквизитах» заполняется само (stat_card_save)
    // v27: профиль кабинета налогоплательщика («Мониторинг КН») → снимок companies.kgd_card (kgd_card_save)
    if (p.action === 'requisites' && robotCode === 'kn_monitoring') {
      const src = p.items ?? p.profile;
      if (JSON.stringify(src ?? '').length > 40_000) return json({ ok: false, error: 'Профиль больше 40 КБ' }, 413);
      const ids0 = await firmIds(p, robot.id);
      const { data: own0 } = ids0 && ids0.length ? await db.from('companies').select('bin').eq('id', ids0[0]).maybeSingle() : { data: null };
      const parsed = kgdCard(src, String(own0?.bin ?? '').replace(/\D/g, ''));
      if (!parsed.pairs && !parsed.tables) {
        // v29: пункт «Профиль» — не прочитан (только фирма заявки, если идёт запуск из фирмы)
        if (ids0 && ids0.length) { const mq = await manualQueue(robotCode); if (!mq || mq.company_id === ids0[0]) await knPoint(ids0[0], 'profile', 'error', 'на странице профиля ничего не найдено'); }
        return json({ ok: true, updated: 0, note: 'Пустой профиль (items) — пропущено' });
      }
      const sc = await reqFirms(p, robot, robotCode, parsed.card.bin, 'кабинета налогоплательщика');
      if ('res' in sc) return sc.res;
      // названия ОКЭД без названия — по справочнику public.oked
      const ok: any[] = parsed.card.oked ?? [];
      if (ok.some((o) => !o[1])) {
        const { data: ref } = await db.from('oked').select('code,name').in('code', ok.map((o) => o[0]));
        parsed.card.oked = ok.map((o) => [o[0], o[1] || (ref ?? []).find((x: any) => x.code === o[0])?.name || '', o[2] ?? null]);
      }
      const snap = { ...parsed.card, raw: parsed.raw, source: 'Кабинет налогоплательщика', run_id: p.run_id ? String(p.run_id) : null, at: new Date().toISOString() };
      const filled: string[] = [], changes: string[] = []; let tasks = 0;
      for (const id of sc.ids) {
        const { data, error } = await db.rpc('kgd_card_save', { p_company: id, p_card: snap });
        if (error) return json({ ok: false, error: error.message }, 500);
        ((data as any)?.filled ?? []).forEach((k: string) => { if (!filled.includes(k)) filled.push(k); });
        ((data as any)?.changes ?? []).forEach((k: string) => { if (!changes.includes(k)) changes.push(k); });
        tasks += Number((data as any)?.tasks ?? 0);
        await knPoint(id, 'profile', 'done');   // v29: пункт «Профиль» прочитан
      }
      return json({ ok: true, updated: sc.ids.length, filled, changes, tasks, recognized: Object.keys(parsed.card).filter((k) => k !== 'bin'),
        kind: parsed.card.kind, oked: (parsed.card.oked ?? []).length, kkm: (parsed.card.kkm ?? []).length });
    }
    if (p.action === 'requisites') {
      if (robotCode !== 'statistics') return json({ ok: false, error: 'Реквизиты принимаются только от роботов «Статистика» (robot: statistics) и «Мониторинг КН» (robot: kn_monitoring)' }, 400);
      // значения — по нашим правилам (регистр, пробелы): ФИО не капсом, адрес/КАТО — названия с заглавной, остальное — как предложение
      const pairs = statPairs(p.raw ?? p.fields).map(([l, v]) => [l, normText(v, normModeOf(l))] as [string, string]);
      if (!pairs.length) return json({ ok: true, updated: 0, note: 'Пустой профиль (raw) — пропущено' });
      if (JSON.stringify(pairs).length > 20_000) return json({ ok: false, error: 'Профиль больше 20 КБ' }, 413);
      const card = statCard(pairs);
      // ИП: подпись БИН/ИИН организации не узнана (отброшены «физ.», «учредитель»…), но среди значений профиля есть ровно 12 цифр
      // БИН/ИИН этой фирмы — это он (совпадает с фирмой, чужую не запишем)
      const sc = await reqFirms(p, robot, robotCode, card.bin, 'статистики',
        (mine) => mine.find((b) => pairs.some(([, v]) => (v.match(/(?<!\d)\d{12}(?!\d)/g) ?? [] as string[]).includes(b))));
      if ('res' in sc) return sc.res;
      const ids = sc.ids;
      card.bin = sc.bin;
      // названия ОКЭД без названия — по справочнику public.oked
      if (card.oked?.some((o: [string, string]) => !o[1])) {
        const { data: ref } = await db.from('oked').select('code,name').in('code', card.oked.map((o: [string, string]) => o[0]));
        card.oked = card.oked.map((o: [string, string]) => [o[0], o[1] || (ref ?? []).find((x: any) => x.code === o[0])?.name || '']);
      }
      if (card.name) card.name = shortForms(card.name);
      // названия ОКЭД — как предложение, с заглавной
      if (card.oked) card.oked = card.oked.map((o: [string, string]) => { const n = normText(o[1], 'sentence'); return [o[0], n.charAt(0).toLocaleUpperCase('ru') + n.slice(1)]; });
      const snap = { ...card, raw: pairs, source: 'Статистика (кабинет респондента)', run_id: p.run_id ? String(p.run_id) : null, at: new Date().toISOString() };
      const filled: string[] = [];
      for (const id of ids) {
        const { data, error } = await db.rpc('stat_card_save', { p_company: id, p_card: snap });
        if (error) return json({ ok: false, error: error.message }, 500);
        ((data as any)?.filled ?? []).forEach((k: string) => { if (!filled.includes(k)) filled.push(k); });
      }
      return json({ ok: true, updated: ids.length, filled, recognized: Object.keys(card).filter((k) => k !== 'bin'), oked: (card.oked ?? []).length });
    }

    if (p.action === 'error') {
      const text = String(p.text ?? '').trim();
      if (!text) return json({ ok: false, error: 'Нужен text' }, 400);
      const firm = shortForms(String(p.firm ?? '').trim()).slice(0, 200);
      const ids = (p.company_id || p.bin) ? ((await firmIds(p, robot.id)) ?? []) : [];
      const now = new Date().toISOString();
      const today = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
      const { data: r, error } = await db.from('robot_runs').insert({
        robot_id: robot.id, company_ids: ids, check_date: today, source: 'schedule', requested_by: null,
        status: 'error', started_at: now, finished_at: now, note: ((firm ? firm + ': ' : '') + text).slice(0, 2000),
      }).select('id').single();
      if (error) return json({ ok: false, error: error.message }, 500);
      // 11.12.2026 (решение Жанны 10:09): ошибка по фирме у «Диагностики» — даты запрета, выключенные сайтом для этого запуска, вернуть сразу
      let daty: unknown = undefined;
      if (robotCode === 'esf_diagnostics') {
        try { daty = await datyRestoreOpen(db, 'run', 'ошибка фирмы'); } catch (e) { console.log('robot-api error daty', String((e as Error).message).slice(0, 200)); }
      }
      return json({ ok: true, error_id: r.id, firms: ids.length, ...(daty ? { daty } : {}) });
    }

    // v22: UiPath синхронизировал фирму с ИС ЭСФ → сразу серверная проверка через OData (esf_diagnostics)
    if (p.action === 'sync_done') {
      if (robot.executor !== 'server') return json({ ok: false, error: 'Робот «' + robot.name + '» не работает на сервере кабинета' }, 400);
      // фирму можно указать адресом базы 1С (в Access у UiPath нет БИН): сравниваем без https://, www., # и / на конце
      const norm = (u: unknown) => String(u ?? '').trim().toLowerCase().replace(/^https?:\/\//, '').replace(/^www\./, '').replace(/[#\/\s]+$/, '');
      let ids: string[] | null;
      if (p.onec_url && !p.bin && !p.company_id) {
        const { data: all } = await db.from('companies').select('id,onec_url').is('archived_at', null).not('onec_url', 'is', null);
        ids = (all ?? []).filter((c: any) => norm(c.onec_url) === norm(p.onec_url)).map((c: any) => c.id);
      } else ids = await firmIds(p, robot.id);
      if (ids === null) return json({ ok: false, error: 'Нужен onec_url, bin (12 цифр) или company_id' }, 400);
      // v24: синхронизация по кнопке из фирмы — проверка только этой фирмы (у других фирм может быть та же база 1С)
      const mq = await manualQueue(robotCode);
      if (mq && ids.includes(mq.company_id)) ids = [mq.company_id];
      if (!ids.length) return json({ ok: true, run_id: null, note: 'Фирмы с такой базой 1С / БИН нет в кабинете' });
      const act = await activeCompanies(robot.id, ids);
      if (!act.length) return json({ ok: true, run_id: null, note: 'Робот у фирмы не подключён или не готов к работе' });
      const { data: run, error } = await db.from('robot_runs').insert({
        robot_id: robot.id, company_ids: act.map((c) => c.company_id), check_date: new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10),
        source: 'schedule', requested_by: null, note: 'после синхронизации с ИС ЭСФ',
      }).select('id').single();
      if (error) return json({ ok: false, error: error.message }, 500);
      return json({ ok: true, run_id: run.id, firm: act[0].name, note: 'Проверка через OData запущена — отчёт появится в кабинете через несколько секунд' });
    }

    // ---- v14: Мониторинг КН — недельный цикл (пн 00:05 + повторы), кабинет решает, что делать по фирме ----
    // kn_day {robot} -> {run, run_day, firms_left}: один быстрый вопрос в начале запуска — есть ли сегодня работа
    if (p.action === 'kn_day') {
      const { data, error } = await db.rpc('kn_day', { p_robot: robot.id });
      if (error) return json({ ok: false, error: error.message }, 500);
      // v28: заявка «только реквизиты» («⟳ Сверить с госпорталами») — работа есть, даже если цикл КН фирмы закрыт
      const mq = await manualQueue(robotCode);
      if (mq && mq.mode === 'requisites') return json({ ok: true, ...(data as Record<string, unknown>), run: true, firms_left: 1 });
      return json({ ok: true, ...(data as Record<string, unknown>) });
    }
    if (p.action === 'kn_plan' || p.action === 'kn_step' || p.action === 'tax_docs') {
      const ids = await firmIds(p, robot.id);
      // v24: на компьютере заявка «↻ Обновить сейчас» — план только по её фирме; другая фирма или фирмы нет в кабинете —
      // в этот запуск делать нечего (плановый проход возьмёт её позже)
      let mqFirm: string | null = null, mqReq = false;
      if (p.action === 'kn_plan') {
        const mq = await manualQueue(robotCode);
        if (mq) {
          mqReq = mq.mode === 'requisites';
          if (!ids || !ids.includes(mq.company_id)) {
            return json({ ok: true, known: !!(ids && ids.length), ls_request: false, ls_process: false, kn: false, requisites: false, reports: [], done: true,
              note: 'сейчас обновляется другая фирма по кнопке — эта фирма в следующий проход' });
          }
          mqFirm = mq.company_id;
        }
      }
      if (!ids || !ids.length) {
        // фирмы нет в кабинете — робот делает всё как раньше, без отчётности
        if (p.action === 'kn_plan') return json({ ok: true, known: false, ls_request: true, ls_process: true, kn: true, requisites: false, reports: [], done: false });
        return json({ ok: true, known: false, note: 'Этой фирмы нет в кабинете — пропущено' });
      }
      const companyId = mqFirm ?? ids[0];
      if (p.action === 'kn_plan' && mqFirm && mqReq) {
        // v28: «⟳ Сверить с госпорталами» — только реквизиты из профиля КНП: процесс (Main.xaml 1.0.10) по плану «|РЕКВИЗИТЫ|»
        // входит в КН, читает профиль и пропускает проверку КН, «Мои документы» и ЛС; цикл КН фирмы не трогаем
        return json({ ok: true, known: true, company_id: companyId, done: false, ls_request: false, ls_process: false, kn: false, reports: [],
          requisites: true, note: 'только реквизиты из профиля КНП (сверка с госпорталами)' });
      }
      if (p.action === 'kn_plan') {
        const force = p.force === true || p.force === 'true';
        const { data, error } = await db.rpc('kn_plan', { p_company: companyId, p_force: force });
        if (error) return json({ ok: false, error: error.message }, 500);
        // v27: реквизиты из профиля КНП — при каждой проверке КН (раз в неделю по дню фирмы) и по «↻ Обновить сейчас» (решение Жанны 06.12.2026)
        const requisites = !!(data as any)?.kn || !!mqFirm || force;
        return json({ ok: true, known: true, company_id: companyId, ...(data as Record<string, unknown>), requisites });
      }
      if (p.action === 'kn_step') {
        const step = String(p.step ?? ''), st = String(p.status ?? 'done');
        // v29: kgd, notices, profile — только пункты проверки (kn_point), в цикл КН (kn_step) не идут
        const OLD = ['ls_request', 'ls', 'kn', 'reports'], NEW = ['kgd', 'notices', 'profile'];
        if (![...OLD, ...NEW].includes(step)) return json({ ok: false, error: 'step: ls_request, ls, kn, reports, kgd, notices или profile' }, 400);
        if (!['done', 'wait', 'error'].includes(st)) return json({ ok: false, error: 'status: done, wait или error' }, 400);
        const note = p.note ? String(p.note).slice(0, 400) : null;
        if (OLD.includes(step)) {
          const { error } = await db.rpc('kn_step', { p_company: companyId, p_step: step, p_status: st, p_note: note });
          if (error) return json({ ok: false, error: error.message }, 500);
        }
        const pe = await knPoint(companyId, step, st, note);
        if (pe && NEW.includes(step)) return json({ ok: false, error: pe }, 500);
        return json({ ok: true });
      }
      // tax_docs: таблица «Мои документы → Налоговая отчётность» как есть (rows: [{столбец: значение}] или JSON-строка)
      let rows: any = p.rows;
      if (typeof rows === 'string') { try { rows = JSON.parse(rows); } catch { rows = null; } }
      if (!Array.isArray(rows)) return json({ ok: false, error: 'Нужен rows — массив строк таблицы' }, 400);
      const docs = rows.map(parseKnDoc).filter((d: any) => d.form);
      // что фирма сдавала: последняя сдача по каждой форме → подсказки «добавить в профиль?»
      const latest: Record<string, any> = {};
      for (const d of docs) {
        const cur = latest[d.form], e = periodEnd(d.period_key) || d.date || '';
        if (!cur || e > cur._e || (e === cur._e && (d.date ?? '') > (cur.date ?? ''))) latest[d.form] = { ...d, _e: e };
      }
      const seen = Object.values(latest).map((d: any) => ({
        company_id: companyId, form_code: d.form, form_title: d.title || null, last_period_key: d.period_key || null, last_date: d.date,
        ogd: [...new Set(docs.filter((x: any) => x.form === d.form && x.period_key === d.period_key).flatMap((x: any) => x.ogd))].sort(),
        updated_at: new Date().toISOString(),
      }));
      if (seen.length) await db.from('tax_form_seen').upsert(seen, { onConflict: 'company_id,form_code' });
      // последняя принятая сдача формы: коды ОГД в порядке КН (kn_ugd → подсказка у кодов УГД в «Реквизитах»); нет принятой в таблице — прежнее не трогаем
      const lastAcc: Record<string, any> = {};
      for (const d of docs) {
        if (!d.accepted) continue;
        const cur = lastAcc[d.form], e = periodEnd(d.period_key) || d.date || '';
        if (!cur || e > cur._e || (e === cur._e && (d.date ?? '') > (cur.date ?? ''))) lastAcc[d.form] = { ...d, _e: e };
      }
      const acc = Object.values(lastAcc).filter((d: any) => d.period_key).map((d: any) => ({
        company_id: companyId, form_code: d.form, acc_period_key: d.period_key, acc_date: d.date,
        acc_ogd: [...new Set(docs.filter((x: any) => x.form === d.form && x.period_key === d.period_key && x.accepted).flatMap((x: any) => x.ogdOrd))],
      }));
      if (acc.length) await db.from('tax_form_seen').upsert(acc, { onConflict: 'company_id,form_code' });
      const { data: plan } = await db.rpc('kn_plan', { p_company: companyId, p_force: false });
      const want: any[] = (plan as any)?.reports ?? [];
      const today = new Date(Date.now() + 5 * 3600e3).toISOString().slice(0, 10);
      const result: any[] = [];
      for (const w of want) {
        const mine = docs.filter((d: any) => d.form === w.form && d.period_key === w.period_key);
        const accDocs = mine.filter((d: any) => d.accepted);
        // несколько ОГД (напр. 700 в 3 налоговые): ждём принятые отчёты во все ОГД, куда сдавали в прошлом периоде
        const pk = prevKey(w.period_key);
        const expOgd = [...new Set(docs.filter((d: any) => d.form === w.form && d.period_key === pk && d.accepted).flatMap((d: any) => d.ogd))].sort() as string[];
        const accOgd = [...new Set(accDocs.flatMap((d: any) => d.ogd))].sort() as string[];
        const missOgd = expOgd.filter((o) => !accOgd.includes(o));
        const ok = accDocs.length > 0 && missOgd.length === 0 ? accDocs[0] : null;
        const best = accDocs[0] ?? mine[0];
        await db.from('tax_filings').upsert({
          company_id: companyId, form_code: w.form, period_key: w.period_key, accepted: !!ok,
          ogd_expected: expOgd.length > 1 ? expOgd : null, ogd_accepted: expOgd.length > 1 ? accOgd : null,
          doc_date: best?.date ?? null, doc_kind: best?.kind ?? null, doc_status: best?.status ?? null, reg_no: best?.reg ?? null,
          raw: best?.raw ?? null, checked_at: new Date().toISOString(),
        }, { onConflict: 'company_id,form_code,period_key' });
        const days = Math.round((Date.parse(w.due) - Date.parse(today)) / 864e5);
        const ogdNote = expOgd.length > 1 ? `ОГД принято ${expOgd.length - missOgd.length} из ${expOgd.length}` + (missOgd.length ? `, нет ${missOgd.join(', ')}` : '') : '';
        result.push({ form: w.form, name: w.name, period: w.period_text, due: w.due, accepted: !!ok, days, conditional: !!w.conditional, acc_date: ok?.date ?? null, acc_kind: ok?.kind ?? null,
          found: best ? [best.status + (best.kind ? ', ' + best.kind : ''), ogdNote].filter(Boolean).join('; ') : null });
      }
      const dRu = (d: string) => d.split('-').reverse().join('.');
      // условные формы (328 — только если был ввоз): после срока отсутствие отчёта — не ошибка; до срока — напоминание «если был ввоз»
      const late = result.filter((r) => !r.accepted && !r.conditional && r.days < 0);
      const soon = result.filter((r) => !r.accepted && r.days >= 0 && r.days <= 7);
      const must = result.filter((r) => !r.conditional || r.accepted);
      const accN = must.filter((r) => r.accepted).length;
      // отметка в карточке робота: заголовок + по строке на каждую ФНО (✓ принят · • к сдаче · ! срок прошёл)
      const pers = [...new Set(must.map((r) => r.period))];
      const head = must.length ? `Налоговая отчётность${pers.length === 1 ? ' за ' + pers[0] : ''} — принято ${accN} из ${must.length}` : 'Налоговая отчётность: в этот срок проверять нечего';
      const formLine = (r: any) => {
        const t = `ФНО ${r.form}${pers.length > 1 ? ' за ' + r.period : ''}`;
        if (r.accepted) return `✓ ${t} — принят${r.acc_date ? ' ' + dRu(r.acc_date) : ''}${r.acc_kind ? ', ' + String(r.acc_kind).toLowerCase() : ''}`;
        return (r.days < 0 ? '! ' : '• ') + t + (r.days < 0 ? ` — не найден, срок был ${dRu(r.due)}` : ` — к сдаче до ${dRu(r.due)}`) + (r.found ? ` (в КН: ${r.found})` : '');
      };
      const label = [head, ...must.map(formLine)].join('\n');
      await db.from('robot_status').upsert({ company_id: companyId, robot_id: robot.id, key: 'tax_check', label, at: new Date().toISOString() }, { onConflict: 'company_id,robot_id,key' });
      if (late.length || soon.length) {
        const line = (r: any) => `ФНО ${r.form} за ${r.period} — ` + (r.days < 0 ? `срок был ${dRu(r.due)}` : (r.days === 0 ? 'срок сегодня' : `срок ${dRu(r.due)}, осталось дней: ${r.days}`)) + (r.found ? ` (в КН: ${r.found})` : ' (в КН не найден)') + (r.conditional ? ' — если был ввоз товаров из ЕАЭС' : '');
        const body = [late.length ? '🔴 Не сдано в срок:\n' + late.map(line).join('\n') : '', soon.length ? '🟠 Скоро срок:\n' + soon.map(line).join('\n') : '']
          .filter(Boolean).join('\n\n') + '\n\nПроверено в кабинете налогоплательщика («Мои документы»): нужен статус «Принят» с видом «Первоначальная» или «Очередная».';
        await db.from('events').insert({ company_id: companyId, robot_id: robot.id, severity: late.length ? 'critical' : 'warning', status: 'new',
          title: late.length ? `Налоговый отчёт не сдан в срок: ${late.map((r) => r.form).join(', ')}` : `Скоро срок сдачи: ${soon.map((r) => r.form).join(', ')}`,
          body, details: { kind: 'tax_check', items: result } });
      }
      await db.rpc('kn_step', { p_company: companyId, p_step: 'reports', p_status: 'done', p_note: null });
      await knPoint(companyId, 'reports', 'done');   // v29: пункт «Налоговые отчёты» прочитан
      return json({ ok: true, rows: rows.length, recognized: docs.length, checked: result.length, accepted: accN, late: late.length, soon: soon.length, result });
    }

    return json({ ok: false, error: 'action: jobs, run_take, run_finish, event, status, eds, requisites, error, sync_done, kn_day, kn_plan, kn_step или tax_docs' }, 400);
  } catch (e) {
    return json({ ok: false, error: String((e as Error).message ?? e) }, 500);
  }
});
