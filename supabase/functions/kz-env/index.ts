// ВРЕМЕННАЯ (перенос базы в РК, 05.12.2026): копирует секреты серверных функций в private.kz_env,
// чтобы скрипт переноса забрал их вместе с базой на db.esepx.kz. Значения наружу не отдаются.
// После переноса функция заменяется пустой, таблица удаляется.
import postgres from 'https://deno.land/x/postgresjs@v3.4.4/mod.js';
Deno.serve(async (req) => {
  // Наружу значения не отдаются: функция только пишет их в закрытую схему private (не видна через API).
  if (req.method !== 'POST') return new Response('no', { status: 405 });
  const skip = /^(SUPABASE_|SB_|DENO_|KZ_|HOME$|PATH$|HOSTNAME$|PWD$|LANG$|TZ$|NO_COLOR$|EDGE_|AWS_|VERIFY_JWT$|JWT_SECRET$)/;
  const env = Object.entries(Deno.env.toObject()).filter(([k]) => !skip.test(k));
  const sql = postgres(Deno.env.get('SUPABASE_DB_URL')!, { max: 1, prepare: false });
  try {
    await sql`create table if not exists private.kz_env (k text primary key, v text not null)`;
    await sql`revoke all on private.kz_env from public, anon, authenticated`;
    await sql`delete from private.kz_env`;
    for (const [k, v] of env) await sql`insert into private.kz_env (k, v) values (${k}, ${v})`;
    return new Response(JSON.stringify({ ok: true, count: env.length, names: env.map(([k]) => k) }), { headers: { 'content-type': 'application/json' } });
  } finally { await sql.end(); }
});
