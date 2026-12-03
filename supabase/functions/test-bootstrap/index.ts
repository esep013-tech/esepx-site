// ВРЕМЕННАЯ функция ТОЛЬКО для проекта esep-test (03.12.2026): берёт схему у боевого schema-export и применяет к своей базе.
// Вызов: POST с заголовком x-export-key = EXPORT_KEY. Каждая команда выполняется отдельно; ответ — счёт и ошибки по шагам.
// Защита: работает, только если SUPABASE_URL — тестовый проект.
import postgres from 'npm:postgres@3.4.4';

const TEST_REF = 'ovupvwfxkueisrdputys';
const PROD = 'https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1/schema-export';

Deno.serve(async (req) => {
  const key = Deno.env.get('EXPORT_KEY') || (globalThis as any).EXPORT_KEY;
  if (!key || req.headers.get('x-export-key') !== key) return new Response('forbidden', { status: 403 });
  if (!(Deno.env.get('SUPABASE_URL') || '').includes(TEST_REF)) return new Response('not a test project', { status: 400 });
  const r = await fetch(PROD, { headers: { 'x-export-key': key } });
  if (!r.ok) return Response.json({ error: 'export ' + r.status + ' ' + (await r.text()).slice(0, 500) }, { status: 502 });
  const { steps } = await r.json();
  const only: string[] | null = (await req.json().catch(() => ({}))).only || null;
  const sql = postgres(Deno.env.get('SUPABASE_DB_URL')!, { prepare: false });
  const report: any[] = [];
  try {
    await sql.unsafe('set check_function_bodies = off');
    // до 3 проходов: команды, упавшие из-за порядка (таблица ссылается на функцию и т.п.), повторяются
    let todo: { step: string; q: string }[] = [];
    for (const s of steps) if (!only || only.includes(s.name)) for (const q of s.sql) todo.push({ step: s.name, q });
    const total = todo.length; let last: { step: string; q: string; m: string }[] = [];
    for (let pass = 0; pass < 3 && todo.length; pass++) {
      const fail: { step: string; q: string; m: string }[] = [];
      for (const t of todo) {
        try { await sql.unsafe(t.q); }
        catch (e) { const m = String((e as any)?.message || e); if (!/already exists|is already member|multiple primary keys/.test(m)) fail.push({ ...t, m }); }
      }
      last = fail; todo = fail.map(({ step, q }) => ({ step, q }));
    }
    report.push({ total, failed: last.length, errors: last.slice(0, 40).map((f) => f.step + ': ' + f.m.slice(0, 200) + ' :: ' + f.q.slice(0, 160)) });
    return Response.json({ report });
  } finally { await sql.end(); }
});
