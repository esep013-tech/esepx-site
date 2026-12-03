// ТОЛЬКО для тестового проекта esep-test: прокси к ТЕСТОВОЙ 1С (trever.freeddns.org) для наполнения демо-данными.
// POST {ops:[{name?, method?:'GET'|'POST'|'PATCH', path, body?}]} -> [{name, status, js|text}]
// В path и body строки вида ${имя.Поле} заменяются значениями из ответов предыдущих шагов.
// Вход в 1С — пользователь «Бухгалтер» без пароля (тестовая база). На боевом проекте и с другим адресом 1С не работает.
const TEST_REF = 'ovupvwfxkueisrdputys';
const BASE = 'https://www.trever.freeddns.org:444/JNEsepx/odata/standard.odata/';
const AUTH = 'Basic ' + btoa(String.fromCharCode(...new TextEncoder().encode('Бухгалтер:')));

Deno.serve(async (req) => {
  const key = Deno.env.get('EXPORT_KEY') || (globalThis as any).EXPORT_KEY;
  if (!key || req.headers.get('x-export-key') !== key) return new Response('forbidden', { status: 403 });
  if (!(Deno.env.get('SUPABASE_URL') || '').includes(TEST_REF)) return new Response('not a test project', { status: 400 });
  const inp = await req.json().catch(() => ({}));
  const trim = inp.trim ?? 1500;
  // ops_url — шаги из файла в репозитории (только raw.githubusercontent.com/esep013-tech/esepx-site)
  const ops: any[] = inp.ops_url && /^https:\/\/raw\.githubusercontent\.com\/esep013-tech\/esepx-site\//.test(inp.ops_url) ? await (await fetch(inp.ops_url)).json() : (inp.ops || []);
  const res: Record<string, any> = {}; const out: any[] = [];
  const sub = (s: string) => s.replace(/\$\{(\w+)\.([^}]+)\}/g, (_m, n, f) => String(res[n]?.[f] ?? ''));
  let meta = '';
  for (const [i, o] of ops.entries()) {
    const name = o.name || 'op' + i;
    if (o.meta) {   // {meta:'Document_X'} -> список свойств типа из $metadata (без табличных частей — они отдельными типами Document_X_Товары)
      if (!meta) meta = await (await fetch(BASE + '$metadata', { headers: { Authorization: AUTH } })).text();
      const m = meta.match(new RegExp('<EntityType Name="' + o.meta + '"[\\s\\S]*?</EntityType>'));
      const props = m ? [...m[0].matchAll(/<Property Name="([^"]+)"\s+Type="([^"]+)"/g)].map((x) => x[1] + ':' + x[2].replace('Edm.', '').replace('StandardODATA.', '')).join(', ') : 'нет типа';
      out.push({ name, meta: props.slice(0, o.trim ?? 6000) }); continue;
    }
    const url = BASE + sub(o.path);
    const body = o.body ? JSON.parse(sub(JSON.stringify(o.body))) : undefined;
    try {
      const r = await fetch(url, { method: o.method || 'GET', headers: { Authorization: AUTH, 'Content-Type': 'application/json', Accept: 'application/json' }, body: body ? JSON.stringify(body) : undefined });
      const t = await r.text(); let js: any = null; try { js = JSON.parse(t); } catch { /* текст */ }
      if (js) res[name] = js;
      out.push({ name, status: r.status, body: (js ? JSON.stringify(js) : t).slice(0, o.trim ?? trim) });
      if (r.status >= 400 && o.stop) break;
    } catch (e) { out.push({ name, error: String(e) }); if (o.stop) break; }
  }
  return Response.json(out);
});
