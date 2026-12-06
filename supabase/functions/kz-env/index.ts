// Отключена после переноса базы в РК (05.12.2026).
Deno.serve(() => new Response('gone', { status: 410 }));
