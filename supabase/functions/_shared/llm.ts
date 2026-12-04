// Одна точка вызова языковой модели для всех функций кабинета (карточка 2026-12-04-pomoshnik-bez-dannyh, П1).
// Больше нигде в функциях нет прямых запросов к OpenAI: сменить модель (например, на модель на сервере в РК) = поменять переменные, без правки кода.
// Переменные (секреты функций):
//   LLM_PROVIDER — openai | local | stub. Не задан: openai, если есть OPENAI_API_KEY, иначе помощник «не подключён».
//   LLM_BASE_URL — для local: адрес OpenAI-совместимого сервера (vLLM, Ollama…), например https://llm.example.kz/v1
//   LLM_MODEL    — своя модель (для openai по-прежнему можно OPENAI_MODEL); LLM_API_KEY — ключ для local (если нужен).
//   stub — без внешних вызовов: ответ строит сама функция (параметр stub). Для esep-test (решение Жанны 04.12.2026: ключа OpenAI в тесте нет).
// Каждый вызов пишется в public.ai_log (что ушло — после масок, что пришло, модель, куда); системный текст — один раз в ai_prompts по sha.

export type LlmMsg = { role: 'system' | 'user' | 'assistant'; content: string };
export type LlmOpts = {
  adm: any;                                  // клиент Supabase со служебным ключом — только для записи журнала
  fn: string;                                // assistant | inv-1c
  user_id?: string | null;
  system: string;
  messages: LlmMsg[];                        // без системного; уже после масок
  json?: boolean;                            // просить строгий JSON
  temperature?: number;
  masked?: Record<string, number>;           // счётчики масок
  pseudo_map?: Record<string, string>;       // метка → id
  guard?: (text: string) => string | null;   // предохранитель: вернул причину — в модель не отправляем
  stub?: (messages: LlmMsg[]) => string;     // ответ в режиме stub
};
export type LlmRes = { ok: boolean; text: string; model: string; provider: string; host: string; blocked?: boolean; error?: string; log_id?: number | null; need_setup?: boolean };

const env = (k: string) => (Deno.env.get(k) || '').trim();

export function llmProvider(): string {
  const p = env('LLM_PROVIDER').toLowerCase();
  if (p === 'openai' || p === 'local' || p === 'stub') return p;
  return env('OPENAI_API_KEY') ? 'openai' : '';
}

async function sha256(s: string) {
  const b = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s));
  return [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, '0')).join('');
}

async function log(o: LlmOpts, row: Record<string, unknown>): Promise<number | null> {
  try {
    const sha = await sha256(o.system);
    await o.adm.from('ai_prompts').upsert({ sha, text: o.system }, { onConflict: 'sha', ignoreDuplicates: true });
    const { data } = await o.adm.from('ai_log').insert({
      user_id: o.user_id || null, fn: o.fn, prompt_sha: sha, sent: o.messages, masked: o.masked || {}, pseudo_map: o.pseudo_map || {}, ...row,
    }).select('id').single();
    return data?.id ?? null;
  } catch { return null; }   // журнал не должен ломать ответ
}

// дописать в строку журнала то, что стало известно после ответа (например, какие инструменты вызваны)
export async function llmLogUpdate(adm: any, id: number | null | undefined, patch: Record<string, unknown>) {
  if (!id) return;
  try { await adm.from('ai_log').update(patch).eq('id', id); } catch { /* журнал не ломает ответ */ }
}

export async function llmChat(o: LlmOpts): Promise<LlmRes> {
  const provider = llmProvider(), t0 = Date.now();
  if (!provider) return { ok: false, need_setup: true, text: '', model: '', provider: '', host: '', error: 'ИИ не подключён: в секретах сервера нет LLM_PROVIDER или OPENAI_API_KEY' };

  // предохранитель: проверяем всё, что уйдёт (кроме системного текста — он наш и без данных)
  if (o.guard) {
    for (const m of o.messages) {
      const why = o.guard(m.content);
      if (why) {
        const id = await log(o, { provider, model: '', host: '', blocked: true, ok: false, error: why, ms: Date.now() - t0 });
        return { ok: false, blocked: true, text: '', model: '', provider, host: '', error: why, log_id: id };
      }
    }
  }

  if (provider === 'stub') {
    const text = o.stub ? o.stub(o.messages) : (o.json ? '{}' : '');
    const id = await log(o, { provider, model: 'stub', host: 'stub', received: text, ok: true, ms: Date.now() - t0 });
    return { ok: true, text, model: 'stub', provider, host: 'stub', log_id: id };
  }

  const base = provider === 'local' ? env('LLM_BASE_URL').replace(/\/+$/, '') : 'https://api.openai.com/v1';
  const key = provider === 'local' ? env('LLM_API_KEY') : env('OPENAI_API_KEY');
  let host = ''; try { host = new URL(base).host; } catch { host = base; }
  if (!base || (provider === 'openai' && !key)) return { ok: false, need_setup: true, text: '', model: '', provider, host, error: 'ИИ не подключён: не задан адрес или ключ модели' };
  // модели по порядку: если первая недоступна ключу, берём следующую
  const MODELS = provider === 'local'
    ? [env('LLM_MODEL')].filter(Boolean)
    : [...new Set([env('LLM_MODEL'), env('OPENAI_MODEL'), 'gpt-4.1', 'gpt-4o', 'gpt-4o-mini'].filter(Boolean))];
  if (!MODELS.length) return { ok: false, need_setup: true, text: '', model: '', provider, host, error: 'ИИ не подключён: не задана модель (LLM_MODEL)' };

  const messages = [{ role: 'system', content: o.system }, ...o.messages];
  let last = '', model = '';
  for (model of MODELS) {
    const body: Record<string, unknown> = { model, messages };
    if (o.temperature != null) body.temperature = o.temperature;
    if (o.json) body.response_format = { type: 'json_object' };
    let r: Response, d: any;
    try {
      r = await fetch(base + '/chat/completions', { method: 'POST', headers: { 'Content-Type': 'application/json', ...(key ? { Authorization: 'Bearer ' + key } : {}) }, body: JSON.stringify(body), signal: AbortSignal.timeout(30000) });   // 30 с
      d = await r.json().catch(() => ({}));
    } catch (e) { last = String((e as Error).message || e); break; }
    if (r.ok) {
      const text = String(d?.choices?.[0]?.message?.content || '').trim();
      const id = await log(o, { provider, model, host, received: text, ok: true, ms: Date.now() - t0 });
      return { ok: true, text, model, provider, host, log_id: id };
    }
    last = String(d?.error?.message || r.status);
    if (!(r.status === 404 || r.status === 403 || /model/i.test(last))) break;   // ошибка не про модель (баланс, ключ) — перебирать незачем
  }
  const id = await log(o, { provider, model, host, ok: false, error: last.slice(0, 500), ms: Date.now() - t0 });
  return { ok: false, text: '', model, provider, host, error: last, log_id: id };
}

// настройка из private.settings (закрытый список ключей — public.server_setting)
export async function serverSetting(adm: any, k: string, def: string): Promise<string> {
  try { const { data, error } = await adm.rpc('server_setting', { p_k: k }); if (error || data == null) return def; return String(data).trim(); } catch { return def; }
}
