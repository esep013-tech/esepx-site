// Сроки хранения вложений к обращениям (карточка docs/tasks/2026-12-09-forma-obrashcheniy.md, этап 2):
// 90 дней после «Сделано» / «Не будем делать» / «Отозвано», у «Не распознан файл» — 30 дней после «Образец разобран».
// Список даёт база (fb_purge_list), удаление — через Storage API (на своём сервере db.esepx.kz файл удаляется с диска;
// delete из storage.objects оставил бы файл на диске), потом база убирает строки вложений, чьих объектов уже нет (fb_purge_done).
// Вызывает расписание fb-files-clean (private.fb_clean_kick) с x-server-key; verify_jwt выключен — доступ проверяется внутри.
//   {}            — удалить, что вышло по сроку (до 500 за раз)
//   {dry: true}   — только показать, сколько и что вышло по сроку, ничего не удалять
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { 'Content-Type': 'application/json; charset=utf-8' } });
const adm = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });

Deno.serve(async (req) => {
  try {
    const skey = req.headers.get('x-server-key') || '';
    if (!skey) return j({ ok: false, error: 'Нет доступа' }, 401);
    const { data: ok } = await adm.rpc('server_robot_key_ok', { p_key: skey });
    if (!ok) return j({ ok: false, error: 'Нет доступа' }, 401);
    const p = await req.json().catch(() => ({} as any));
    const { data: list, error } = await adm.rpc('fb_purge_list', { p_limit: 500 });
    if (error) return j({ ok: false, error: error.message }, 500);
    const paths: string[] = (list || []).map((x: unknown) => String(x)).filter(Boolean);
    if (p.dry) return j({ ok: true, dry: true, due: paths.length, paths: paths.slice(0, 50) });
    let removed = 0, done = 0; const errors: string[] = [];
    for (let i = 0; i < paths.length; i += 100) {
      const part = paths.slice(i, i + 100);
      const { data, error: e } = await adm.storage.from('fb-files').remove(part);
      if (e) { errors.push(e.message); continue; }
      removed += (data || []).length;
      // объекта уже нет (удалён раньше) — строка тоже уходит: fb_purge_done проверяет, что объекта нет в бакете
      const { data: n, error: e2 } = await adm.rpc('fb_purge_done', { p_paths: part });
      if (e2) errors.push(e2.message); else done += Number(n) || 0;
    }
    return j({ ok: !errors.length, due: paths.length, removed, feedback_marked: done, errors });
  } catch (e) {
    return j({ ok: false, error: String((e as Error).message || e) }, 500);
  }
});
