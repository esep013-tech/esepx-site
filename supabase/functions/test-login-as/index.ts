// ТОЛЬКО ТЕСТОВЫЙ САЙТ (esep-test, ovupvwfxkueisrdputys): «Войти как» — переключение между демо-ролями
// без паролей и писем (docs/tasks/2026-12-03-test-perekluchatel-roley.md).
// POST {email} → {ok, token_hash}; кабинет сам вызывает sb.auth.verifyOtp({type:'magiclink', token_hash}).
// Вызывать может администратор ESEP или любой демо-пользователь (чтобы вернуться обратно); цель — только демо-почта.
// В любом другом проекте отвечает 403 «только тест». verify_jwt = true.
import { createClient } from 'npm:@supabase/supabase-js@2.45.4';

const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const j = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { ...cors, 'Content-Type': 'application/json; charset=utf-8' } });

const TEST_REF = 'ovupvwfxkueisrdputys';
const DEMO = [
  'esep013@gmail.com',                 // Администратор ESEP + главный бухгалтер демо-фирм
  'esep013+vladelec@gmail.com',        // Владелец без прав администратора
  'esep013+rukovoditel@gmail.com',     // Руководитель
  'esep013+glavbuh@gmail.com',         // Главный бухгалтер
  'esep013+operator@gmail.com',        // Оператор 1С
  'esep013+soprovozhdenie@gmail.com',  // Сопровождение
];

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  const url = Deno.env.get('SUPABASE_URL') || '';
  if (!url.includes(TEST_REF)) return j({ ok: false, error: 'Только тест' }, 403);
  try {
    const sbUser = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } });
    const adm = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    const { data: me } = await sbUser.auth.getUser();
    if (!me?.user) return j({ ok: false, error: 'Войдите в кабинет' }, 401);
    const myEmail = String(me.user.email || '').toLowerCase();
    let allowed = DEMO.includes(myEmail);
    if (!allowed) { const { data: a } = await sbUser.rpc('am_i_admin'); allowed = !!a; }
    if (!allowed) return j({ ok: false, error: 'Только для администратора ESEP и демо-пользователей' }, 403);

    const p = await req.json().catch(() => ({} as any));
    const email = String(p.email || '').trim().toLowerCase();
    if (!DEMO.includes(email)) return j({ ok: false, error: 'Можно войти только как демо-пользователь' }, 400);

    // generateLink письмо не отправляет — только создаёт одноразовый токен
    const { data, error } = await adm.auth.admin.generateLink({ type: 'magiclink', email, options: { redirectTo: 'https://test.esepx.kz/cabinet/' } });
    const th = (data as any)?.properties?.hashed_token;
    if (error || !th) return j({ ok: false, error: 'Не получилось: ' + (error?.message || 'нет токена') });
    return j({ ok: true, token_hash: th });
  } catch (e) {
    return j({ ok: false, error: String((e as Error)?.message || e) }, 500);
  }
});
