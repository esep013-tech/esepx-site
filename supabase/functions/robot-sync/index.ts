// Робот UiPath «Диагностика» в начале работы спрашивает кабинет: какие фирмы отмечены для синхронизации с ИС ЭСФ.
// Заголовок x-robot-key (тот же ключ, что у robot-api). Тело: {"action":"sync_take","robot":"esf_diagnostics"}.
// Ответ: {"ok":true,"request_id":"…"|null,"firms":[{"bin","onec_url","name"}]}.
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
    if (p.action === 'sync_take' && data && (data as any).ok !== false && !((data as any).firms || []).length) {
      const { data: rs, error: e2 } = await db.from('company_robots')
        .select('enabled,status,robots!inner(code),companies!inner(bin,onec_url,name,archived_at)')
        .eq('robots.code', code).eq('enabled', true).eq('status', 'active').is('companies.archived_at', null);
      if (e2) return json({ ok: false, error: e2.message }, 500);
      const firms = (rs || []).map((x: any) => x.companies).filter((c: any) => c && String(c.onec_url || '').trim() && String(c.bin || '').replace(/\D/g, '').length === 12)
        .map((c: any) => ({ bin: c.bin, onec_url: String(c.onec_url).trim(), name: c.name }));
      return json({ ...(data as Record<string, unknown>), ok: true, request_id: (data as any).request_id ?? null, firms, all: true });
    }
    return json(data);
  } catch (e) {
    return json({ ok: false, error: String((e as Error).message ?? e) }, 500);
  }
});
