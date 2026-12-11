// Робот UiPath «Диагностика» в начале работы спрашивает кабинет: какие фирмы отмечены для синхронизации с ИС ЭСФ.
// Заголовок x-robot-key (тот же ключ, что у robot-api). Тело: {"action":"sync_take","robot":"esf_diagnostics"}.
// Ответ: {"ok":true,"request_id":"…"|null,"firms":[{"id","bin","onec_url","name"}]}. 12.12.2026: «Диагностике» — только готовые фирмы
// (SQL onec_robot_firms → private.diag_not_ready: ключ ЭЦП, адрес 1С, своя база, права «Робота»); по неготовой — строка robot_status not_ready.
// Заявка из кабинета (request_id) — только её фирмы: нет готовых — пустой список, «все фирмы» не подставляются («Запуск из фирмы — только эта фирма»).
// 07.12.2026 (решение Жанны): Access больше не источник фирм — если отмеченных нет, кабинет сам отдаёт все фирмы,
// у которых робот подключён (enabled, status active) и заполнен адрес 1С («all»:true). Из Access робот берёт только ЭЦП и пароль.
// {"action":"stop_check","robot":"…"} -> {"ok":true,"stop":true|false} — просили ли в кабинете остановиться после текущей фирмы.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const json = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { 'Content-Type': 'application/json; charset=utf-8' } });

Deno.serve(async (req) => {
  try {
    const key = req.headers.get('x-robot-key') ?? '';
    if (!key.startsWith('esep_')) return json({ ok: false, error: 'Нет ключа x-robot-key' }, 401);
    const { data: valid } = await db.rpc('robot_api_check_key', { p_key: key });
    if (!valid) return json({ ok: false, error: 'Ключ не подходит' }, 401);
    const p = await req.json().catch(() => ({} as any));
    if (p.action !== 'sync_take' && p.action !== 'stop_check') return json({ ok: false, error: 'action: sync_take или stop_check' }, 400);
    const code = String(p.robot || 'esf_diagnostics');
    const { data, error } = await db.rpc(p.action === 'stop_check' ? 'robot_stop_check' : 'sync_take', { p_robot_code: code });
    if (error) return json({ ok: false, error: error.message }, 500);
    if (p.action === 'sync_take' && data && (data as any).ok !== false && !(data as any).request_id && !((data as any).firms || []).length) {
      const { data: rs, error: e2 } = await db.from('company_robots')
        .select('company_id,robot_id,enabled,status,robots!inner(code),companies!inner(bin,onec_url,name,archived_at)')
        .eq('robots.code', code).eq('enabled', true).eq('status', 'active').is('companies.archived_at', null);
      if (e2) return json({ ok: false, error: e2.message }, 500);
      // 12.12.2026: отбор готовых фирм — только в SQL onec_robot_firms (как robot-api firms и sync_take): фирмы без адреса 1С и без БИН
      // тоже уходят туда — им ставится строка «✕ Не проверено: …» у робота фирмы (карточка 2026-12-11-diagnostika-otbor)
      const ok = (rs || []).filter((x: any) => x.companies);
      let firms: any[] = [];
      if (ok.length) {
        const { data: rf, error: e3 } = await db.rpc('onec_robot_firms', { p_robot: ok[0].robot_id, p_ids: ok.map((x: any) => x.company_id) });
        if (e3) return json({ ok: false, error: e3.message }, 500);
        firms = ((rf || []) as any[]).map((c: any) => ({ id: c.id, bin: c.bin, onec_url: String(c.onec_url ?? '').trim(), name: c.name, ...(c.onec_error ? { onec_error: c.onec_error } : {}) }));
      }
      return json({ ...(data as Record<string, unknown>), ok: true, request_id: (data as any).request_id ?? null, firms, all: true });
    }
    return json(data);
  } catch (e) {
    return json({ ok: false, error: String((e as Error).message ?? e) }, 500);
  }
});
