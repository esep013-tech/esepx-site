// Запуск процессов UiPath Orchestrator из кабинета ESEP (только администратор).
// Секреты: UIPATH_CLIENT_ID, UIPATH_CLIENT_SECRET (External Application, scopes: OR.Jobs, OR.Execution.Read)
// Необязательно: UIPATH_ORG (esep), UIPATH_TENANT (DefaultTenant), UIPATH_FOLDER_ID (6103440)
// action: processes -> список процессов папки (с названием робота в кабинете; переехавшие на сервер — hidden);
//         jobs {name} -> последние 5 заданий процесса (статус, время, ошибка);
//         start {release_key, name} -> запустить 1 задание; если этот процесс уже идёт или ждёт робота — не запускаем второй раз
//         active -> все идущие и ждущие задания папки (любым путём запущенные: «Управление», расписание, очередь, сам UiPath);
//                   diag: true — задание «Диагностики» (останавливать через diag_stop)
//         job_stop {job_id, mode:'soft'|'kill'} -> остановить одно задание папки (soft — UiPath SoftStop, kill — немедленно)
// Для тех, кому администратор разрешил запуск UiPath (profiles.can_run_uipath), и для администратора:
//         diag_start {request_id} -> запустить «Диагностику» по отмеченным фирмам (список робот заберёт сам, sync_requests);
//         diag_state {request_id, job_id} -> состояние задания; закончилось — запрос закрывается
//         diag_stop {mode:'soft'|'kill', request_id?} -> soft: робот закончит текущую фирму и остановится (флаг robot_stops; задание в очереди — снимается);
//                                                       kill: задание прерывается немедленно
//         ls_start -> «Обновить» лицевые счета: сегодняшняя проверка ЛС по своим фирмам заново (RPC ls_refresh_request)
//                     и запуск «Мониторинга КН» как по расписанию (ПоРасписанию = true: робот берёт только то, что попросил кабинет)
//         ls_state {job_id} -> состояние этого задания (ждёт робота / работает / закончено / ошибка)
// Очередь «↻ Обновить сейчас» (база, x-server-key, cron раз в минуту): queue_kick — см. queueKick ниже.
// Сам UiPath (токен, задания, запуск) — в _shared/uipath.ts; UIPATH_FAKE=1 (esep-test) — в cloud.uipath.com не ходим.
// По расписанию (база, заголовок x-server-key): diag_start {request_id} — «Диагностика» каждый рабочий день в 07:00
//         (private.diag_schedule_kick). Робот не принял запуск — запрос закрывается с пометкой, отчёты по старым данным не строятся.
// 11.12.2026: diag_stop с прерыванием (или без работающих заданий) и diag_state, когда задание кончилось, — «Даты запрета изменения»,
//         выключенные сайтом для «Диагностики», возвращаются сразу (datyBack, _shared/daty_zapreta.ts).
// Пользователям названия инструментов не показываем: «робот на компьютере ESEP».
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';
import { ACTIVE, busyUser, jobsOf, orch, titleOf, uipathActive, uipathFake, uipathJob, uipathOnline, uipathReady, uipathRelease, uipathStart, uipathStartKey, uipathToken } from '../_shared/uipath.ts';
import { datyRestoreOpen } from '../_shared/daty_zapreta.ts';

// «Диагностика поступлений и реализаций» остановлена или её задание кончилось — «Даты запрета изменения», выключенные сайтом, вернуть сразу
// (решение Жанны 11.12.2026 10:09, _shared/daty_zapreta.ts). Ошибка не мешает ответу кнопке — она уходит в «Управление → Ошибки».
async function datyBack(why: string) {
  try {
    const adm = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    await datyRestoreOpen(adm, 'all', why);
  } catch (e) { console.log('orchestrator daty', String((e as Error).message || e).slice(0, 200)); }
}

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });
const RETRY_MIN = 5;   // на компьютере ESEP нажали «Отмена» в предупреждении — повтор через 5 мин
const FAKE_MS = 2 * 60e3;   // заглушка теста: «робот работает» 2 мин

// Очередь «↻ Обновить сейчас» (cron раз в минуту, private.uipath_queue_kick → x-server-key):
// 1) заявки «на компьютере» — по состоянию задания: идёт → ждём; закончилось → done/error; busy_user («Отмена» в предупреждении) → снова в очередь через 5 мин;
// 2) пауза в «Управлении» или компьютер занят (любое активное задание в папке / робот не подключён) → ничего не делаем;
// 3) свободен → берём первую заявку (uipath_queue_take), готовим данные (uipath_queue_prepare) и запускаем робота.
async function queueKick(db: any) {
  const { data: cfg, error } = await db.rpc('uipath_queue_cfg');
  if (error) return { ok: false, error: error.message };
  const fake = uipathFake();
  if (!fake && !uipathReady()) return { ok: true, idle: 'робот не подключён к кабинету' };
  const tk = fake ? '' : await uipathToken();
  let open = 0;
  for (const s of (cfg.started || []) as any[]) {
    const age = Date.now() - new Date(s.started_at).getTime();
    if (s.fake) {
      if (age < FAKE_MS) { open++; continue; }
      if (cfg.fake_user) await db.rpc('uipath_queue_mark', { p_id: s.id, p_status: 'queued', p_note: 'работу отложили на компьютере ESEP — повтор через ' + RETRY_MIN + ' мин. (тест)', p_retry_min: RETRY_MIN });
      else await db.rpc('uipath_queue_fake_done', { p_id: s.id });
      continue;
    }
    if (fake) { open++; continue; }   // настоящая заявка в тесте — не трогаем
    if (!s.job_id) {   // запуск не дошёл до робота
      if (age > 5 * 60e3) await db.rpc('uipath_queue_mark', { p_id: s.id, p_status: 'error', p_note: 'робот на компьютере ESEP не принял запуск' });
      else open++;
      continue;
    }
    try {
      const x = await uipathJob(Number(s.job_id), tk);
      if (!x.over) { open++; continue; }
      if (busyUser(x)) await db.rpc('uipath_queue_mark', { p_id: s.id, p_status: 'queued', p_note: 'работу отложили на компьютере ESEP — повтор через ' + RETRY_MIN + ' мин.', p_retry_min: RETRY_MIN });
      else if (x.state === 'Successful') await db.rpc('uipath_queue_mark', { p_id: s.id, p_status: 'done' });
      else await db.rpc('uipath_queue_mark', { p_id: s.id, p_status: 'error', p_note: 'робот закончил с ошибкой' + (x.info ? ': ' + x.info.slice(0, 200) : '') });
    } catch (e) { open++; console.error('queue_kick job', s.job_id, String((e as Error).message ?? e)); }
  }
  if (open) return { ok: true, busy: 'заявка уже на компьютере' };
  if (cfg.pause) return { ok: true, idle: 'пауза' };
  if (!cfg.queued) return { ok: true, idle: 'очередь пуста' };
  if (fake) {
    if (cfg.fake_busy) return { ok: true, busy: 'занят (тест)' };
  } else {
    const act = await uipathActive(tk);
    if (act.length) return { ok: true, busy: act[0].release + ' · ' + act[0].state };
    if ((await uipathOnline(tk)) === false) return { ok: true, busy: 'робот не подключён (компьютер выключен?)' };
  }
  const { data: t, error: te } = await db.rpc('uipath_queue_take', { p_fake: fake });
  if (te) return { ok: false, error: te.message };
  if (!t) return { ok: true, idle: 'нечего брать' };
  try {
    // данные для робота готовим и в заглушке (пишется только база): так в esep-test проверяется всё, кроме самого UiPath
    const { data: prep, error: pe } = await db.rpc('uipath_queue_prepare', { p_id: t.id });
    if (pe && /уже идёт/.test(pe.message)) {
      // синхронизация с ИС ЭСФ уже открыта (запуск из «Управления» или по расписанию) — не ошибка: подождать и повторить
      await db.rpc('uipath_queue_mark', { p_id: t.id, p_status: 'queued', p_note: 'синхронизация с ИС ЭСФ уже идёт — повтор через ' + RETRY_MIN + ' мин.', p_retry_min: RETRY_MIN });
      return { ok: true, retry: t.id };
    }
    if (pe) throw new Error(/does not exist/.test(pe.message) ? 'обновление этого робота по кнопке ещё не готово' : pe.message);
    if (fake) return { ok: true, started: t.id, fake: true };
    const job = await uipathStart(t.robot, (prep && prep.args) || {}, tk);
    if (!job.id) throw new Error('робот не принял запуск');
    await db.rpc('uipath_queue_mark', { p_id: t.id, p_status: 'started', p_job: job.id });
    if (t.robot === 'esf_diagnostics' && prep && prep.ref_id) await db.from('sync_requests').update({ job_id: job.id }).eq('id', prep.ref_id);
    return { ok: true, started: t.id, job_id: job.id };
  } catch (e) {
    const m = String((e as Error).message ?? e);
    await db.rpc('uipath_queue_mark', { p_id: t.id, p_status: 'error', p_note: m.replace(/UiPath|Orchestrator/g, 'робот').slice(0, 250) });
    return { ok: false, error: m };
  }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  let late: null | ((m: string) => Promise<unknown>) = null;   // запуск по расписанию упал до старта — закрыть запрос
  try {
    const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const p = await req.json().catch(() => ({} as any));
    // запуск по расписанию из базы: ключ сервера вместо входа пользователя, разрешён только diag_start
    const skey = req.headers.get('x-server-key') || '';
    let db: any = null;
    if (skey) {
      db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
      const { data: ok } = await db.rpc('server_robot_key_ok', { p_key: skey });
      if (!ok || (p.action !== 'diag_start' && p.action !== 'queue_kick')) return j({ ok: false, error: 'Нет доступа' }, 403);
      if (p.action === 'queue_kick') return j(await queueKick(db));
      const rid0 = String(p.request_id || '');
      if (/^[0-9a-f-]{36}$/i.test(rid0)) late = (m) => db.from('sync_requests').update({ finished_at: new Date().toISOString(), note: 'по расписанию не запущено: ' + m.slice(0, 200) }).eq('id', rid0).is('finished_at', null).is('job_id', null);
    }
    const diag = p.action === 'diag_start' || p.action === 'diag_state' || p.action === 'diag_stop' || p.action === 'ls_start' || p.action === 'ls_state';
    const { data: adm } = db ? { data: true } : await sb.rpc(diag ? 'can_run_uipath' : 'am_i_admin');
    if (!adm) return j({ ok: false, error: diag ? (p.action === 'ls_start' || p.action === 'ls_state' ? 'Запуск робота вам не разрешён' : 'Запуск синхронизации с ИС ЭСФ вам не разрешён') : 'Только для администратора ESEP' }, 403);
    if (!uipathReady() || uipathFake()) { if (late) await late('робот не подключён к кабинету'); return j({ ok: false, need_setup: true, error: 'UiPath ещё не подключён к кабинету' }); }
    const tk = await uipathToken();
    if (p.action === 'diag_start') {
      const rid = String(p.request_id || '');
      if (!/^[0-9a-f-]{36}$/i.test(rid)) return j({ ok: false, error: 'Нет запроса на синхронизацию' }, 400);
      // по расписанию: не получилось запустить — запрос закрываем сразу, иначе он провисит 2 часа и не даст запустить вручную
      const drop = async (why: string) => { if (late) await late(why); };
        const rel = await uipathRelease('esf_diagnostics', tk);
        if (!rel) { await drop('робот не найден'); return j({ ok: false, error: 'Робот синхронизации с ИС ЭСФ не найден на компьютере ESEP' }); }
        const busy = (await jobsOf(rel.Name, tk, 10)).find((x: any) => ACTIVE.includes(x.state));
        if (busy) { await drop('робот уже ' + (busy.state === 'Pending' ? 'ждёт в очереди' : 'работает')); return j({ ok: false, busy: true, error: 'Синхронизация с ИС ЭСФ уже ' + (busy.state === 'Pending' ? 'ждёт свободного робота' : 'выполняется') + ' — дождитесь окончания.' }); }
        const job = await uipathStartKey(rel.Key, {}, tk);
        if (job.id) { if (db) await db.from('sync_requests').update({ job_id: job.id }).eq('id', rid); else await sb.rpc('sync_request_job', { p_id: rid, p_job: job.id }); }
        else await drop('робот не принял запуск');
        return j({ ok: true, job_id: job.id, state: job.state, name: rel.Name });
    }
    if (p.action === 'ls_start') {
      const { data: q, error: qe } = await sb.rpc('ls_refresh_request');
      if (qe) return j({ ok: false, error: qe.message });
      if (!q || !q.firms) return j({ ok: false, error: 'Нет фирм, по которым можно обновить лицевые счета' });
      const rel = await uipathRelease('kn_monitoring', tk);
      if (!rel) return j({ ok: false, error: 'Робот «Мониторинг кабинета налогоплательщика» не найден на компьютере ESEP' });
      const busy = (await jobsOf(rel.Name, tk, 10)).find((x: any) => ACTIVE.includes(x.state));
      if (busy) return j({ ok: true, busy: true, firms: q.firms, name: rel.Name });
      const job = await uipathStartKey(rel.Key, { 'ПоРасписанию': true }, tk);
      return j({ ok: true, job_id: job.id, state: job.state, firms: q.firms, name: rel.Name });
    }
    if (p.action === 'ls_state') {
      const jid = Number(p.job_id || 0); if (!jid) return j({ ok: false, error: 'Нет задания' }, 400);
      const x = await orch('/odata/Jobs(' + jid + ')?$select=Id,State,Info,StartTime,EndTime,HostMachineName', tk);
      return j({ ok: true, state: x.State, start: x.StartTime, end: x.EndTime, over: !ACTIVE.includes(x.State), info: x.State === 'Faulted' || x.State === 'Stopped' ? String(x.Info || '').slice(0, 300) : undefined });
    }
    if (p.action === 'diag_state') {
      const rid = String(p.request_id || ''), jid = Number(p.job_id || 0);
      if (!/^[0-9a-f-]{36}$/i.test(rid) || !jid) return j({ ok: false, error: 'Нет задания' }, 400);
      const x = await orch('/odata/Jobs(' + jid + ')?$select=Id,State,Info,StartTime,EndTime', tk);
      const over = !ACTIVE.includes(x.State);
      if (over) await sb.rpc('sync_request_finish', { p_id: rid, p_note: x.State === 'Successful' ? null : 'робот закончил: ' + x.State + (x.Info ? ' — ' + String(x.Info).slice(0, 200) : '') });
      // 11.12.2026 (решение Жанны 10:09): задание кончилось (в т. ч. Stopped / Faulted) — даты запрета, выключенные сайтом, вернуть сразу.
      // Только если других заданий «Диагностики» сейчас нет: опрос по старому job_id не должен вернуть базу идущего нового запуска.
      if (over) {
        let other = true;
        try { const rel = await uipathRelease('esf_diagnostics', tk); other = !!rel && (await jobsOf(rel.Name, tk, 10)).some((y: any) => ACTIVE.includes(y.state) && Number(y.id) !== jid); }
        catch { other = true; }   // не узнали — не трогаем, вернёт сторож-страховка
        if (!other) await datyBack('задание ' + x.State);
      }
      return j({ ok: true, state: x.State, over });
    }
    if (p.action === 'diag_stop') {
      const kill = p.mode === 'kill', rid = String(p.request_id || '');
      const rel = await uipathRelease('esf_diagnostics', tk);
      const act = rel ? (await jobsOf(rel.Name, tk, 10)).filter((x: any) => ACTIVE.includes(x.state)) : [];
      // флаг для робота: в начале следующей фирмы он его увидит и дальше не пойдёт
      await sb.rpc('robot_stop_request', { p_robot_code: 'esf_diagnostics', p_note: kill ? 'прервано пользователем' : 'остановлено пользователем' });
      // жёстко — прерываем всё; мягко — снимаем только то, что ещё ждёт в очереди (работающий робот остановится сам)
      const ids = act.filter((x: any) => kill || x.state === 'Pending').map((x: any) => x.id);
      if (ids.length) await orch('/odata/Jobs/UiPath.Server.Configuration.OData.StopJobs', tk, { method: 'POST', body: JSON.stringify({ jobIds: ids, strategy: kill ? 'Kill' : 'SoftStop' }) });
      const running = act.filter((x: any) => x.state !== 'Pending').length;
      // прервано (Kill) или работающих не было — робот уже не вернёт даты запрета сам: вернуть сразу (мягкая остановка — робот вернёт в конце фирмы)
      if (kill || !running) await datyBack(kill ? 'прервано' : 'остановлено');
      if (/^[0-9a-f-]{36}$/i.test(rid) && (kill || !running)) await sb.rpc('sync_request_finish', { p_id: rid, p_note: kill ? 'прервано пользователем' : 'остановлено пользователем до начала работы' });
      return j({ ok: true, stopped: ids.length, running: kill ? 0 : running });
    }
    if (p.action === 'active') {
      const dg = /Диагностик/i;
      return j({ ok: true, jobs: (await uipathActive(tk)).map((x: any) => ({ ...x, title: titleOf(x.release || '').title, diag: dg.test(x.release || '') })) });
    }
    if (p.action === 'job_stop') {
      const jid = Number(p.job_id || 0), kill = p.mode === 'kill'; if (!jid) return j({ ok: false, error: 'Нет задания' }, 400);
      const x = await orch('/odata/Jobs(' + jid + ')?$select=Id,State', tk);
      if (!ACTIVE.includes(x.State)) return j({ ok: true, already: true, state: x.State });
      await orch('/odata/Jobs/UiPath.Server.Configuration.OData.StopJobs', tk, { method: 'POST', body: JSON.stringify({ jobIds: [jid], strategy: kill || x.State === 'Pending' ? 'Kill' : 'SoftStop' }) });
      return j({ ok: true, state: x.State });
    }
    if (p.action === 'processes') {
      const b = await orch("/odata/Releases?$select=Key,Name,ProcessKey,ProcessVersion,Description&$orderby=Name", tk);
      return j({ ok: true, processes: (b.value || []).map((x: any) => ({ key: x.Key, name: x.Name, version: x.ProcessVersion, ...titleOf(x.Name) })) });
    }
    if (p.action === 'jobs') {
      const name = String(p.name || ''); if (!name) return j({ ok: false, error: 'Не выбран процесс' }, 400);
      return j({ ok: true, jobs: await jobsOf(name, tk) });
    }
    if (p.action === 'start') {
      const key = String(p.release_key || ''), name = String(p.name || '');
      if (!/^[0-9a-f-]{36}$/i.test(key)) return j({ ok: false, error: 'Не выбран робот' }, 400);
      if (name && titleOf(name).hidden) return j({ ok: false, error: 'Этот робот теперь работает на сервере кабинета — запустите его в «Запустить проверку» или в «Фирмы → Запуск и отчёты»' });
      // защита от двойного запуска: два робота с 1С и ЭЦП на одном компьютере мешают друг другу
      if (name) {
        const busy = (await jobsOf(name, tk, 10)).find((x: any) => ACTIVE.includes(x.state));
        if (busy) return j({ ok: false, busy: true, error: '«' + titleOf(name).title + '» уже ' + (busy.state === 'Pending' ? 'ждёт свободного робота' : 'выполняется') + ' — второй раз не запускаю. Дождитесь окончания.' });
      }
      const job = await uipathStartKey(key, {}, tk);
      return j({ ok: true, job_id: job.id, state: job.state });
    }
    return j({ ok: false, error: 'action: processes, jobs, start, active, job_stop, diag_start, diag_state, diag_stop, ls_start или ls_state' }, 400);
  } catch (e) {
    const m = String((e as Error).message ?? e);
    if (late) await late(m).catch(() => null);
    return j({ ok: false, error: /UiPath|Orchestrator|scope|App ID/i.test(m) ? 'Робот на компьютере ESEP сейчас недоступен. ' + m.replace(/UiPath|Orchestrator/g, 'робот') : m }, 200);
  }
});
