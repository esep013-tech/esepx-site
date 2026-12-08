#!/usr/bin/env python3
# Правка процесса UiPath «Статистика» (Main.xaml + project.json) поверх patch_stat_only_requisites.py (1.0.26 / 1.0.27):
# «Сводка для меня» (Telegram администратору ESEP) по запуску «только реквизиты» («⟳ Сверить с госпорталами») —
# короткая строка «реквизиты из кабинета статистики сверены, отчёты не проверялись», без счётчиков отчётов
# («📝 Есть отчёты к сдаче: 0 … ✅ Нет: 0») и без хвоста «Статистические отчеты к сдаче ⏹️» (Жанна 08.12.2026 17:57).
# Обычный запуск и запуск, где была ошибка или отчёты, — сводка как раньше. Клиентам робот не пишет (чат пустой — рассылает кабинет).
# Карточка docs/tasks/2026-12-08-stat-nadpisi-sverka.md.
# Запуск: python3 -I patch_stat_svodka_rekv.py <папка с текущим Main.xaml и project.json> <папка для результата>
# Исходник не меняется. Правка — текстовая (BOM, переводы строк и экранирование файла сохраняются), каждый якорь — ровно один раз.
# Нет project.json в исходной папке — меняется только Main.xaml (номер версии поднять в Studio при публикации).
import os, sys, xml.dom.minidom

src, dst = sys.argv[1], sys.argv[2]
raw = open(os.path.join(src, 'Main.xaml'), 'rb').read()
BOM = raw.startswith(b'\xef\xbb\xbf')
s = raw.decode('utf-8-sig')
CRLF = '\r\n' in s
if CRLF:
    s = s.replace('\r\n', '\n')
if 'ТолькоРеквизиты' not in s or 'Dim rq = lines.FindAll' not in s:
    sys.exit('Main.xaml без правки «только реквизиты» (patch_stat_only_requisites.py) — сначала её')
if 'реквизиты из кабинета статистики сверены' in s:
    sys.exit('Main.xaml уже содержит эту правку')

def once(anchor):
    n = s.count(anchor)
    if n != 1:
        sys.exit('якорь найден %d раз: %r' % (n, anchor[:120]))
    return s.index(anchor)

def replace(anchor, text):
    global s
    once(anchor)
    s = s.replace(anchor, text)

# 1) «Сводка для меня»: в запуске только сверка реквизитов (все фирмы — 🗂, ошибок и отчётов нет) — короткий текст, начинается с «🗂»
A = 'СообщСтатОтч = sb.ToString().TrimEnd()&#xA;If СообщСтатОтч.Length &gt; 3900'
replace(A, (
    'СообщСтатОтч = sb.ToString().TrimEnd()&#xA;'
    '\' сверка с госпорталами: только реквизиты — без счётчиков отчётов и без «Статистические отчеты к сдаче»&#xA;'
    'If rq.Count &gt; 0 AndAlso rq.Count = всего Then&#xA;'
    '    Dim kr As New System.Text.StringBuilder()&#xA;'
    '    kr.AppendLine(&quot;🗂 Статистика &quot; &amp; DateTime.Now.ToString(&quot;dd.MM.yyyy HH:mm&quot;) &amp; &quot;: реквизиты из кабинета статистики сверены (сверка с госпорталами), отчёты не проверялись&quot;)&#xA;'
    '    For Each x In rq : kr.AppendLine(&quot;• &quot; &amp; cut(x)) : Next&#xA;'
    '    If eds.Count &gt; 0 Then&#xA;'
    '        kr.AppendLine() : kr.AppendLine(&quot;🔑 ЭЦП:&quot;)&#xA;'
    '        For Each x In eds : kr.AppendLine(x) : Next&#xA;'
    '    End If&#xA;'
    '    If времяТекст &lt;&gt; &quot;&quot; Then kr.AppendLine(времяТекст)&#xA;'
    '    СообщСтатОтч = kr.ToString().TrimEnd()&#xA;'
    'End If&#xA;'
    'If СообщСтатОтч.Length &gt; 3900'))

# 2) Send Message администратору: хвост «Статистические отчеты к сдаче ⏹️» — только у обычной сводки
replace('TextMessage="[СообщСтатОтч &amp; Environment.NewLine &amp; &quot;Статистические отчеты к сдаче ⏹️&quot;]"',
        'TextMessage="[СообщСтатОтч &amp; If(СообщСтатОтч.StartsWith(&quot;🗂&quot;), &quot;&quot;, Environment.NewLine &amp; &quot;Статистические отчеты к сдаче ⏹️&quot;)]"')

xml.dom.minidom.parseString(s.encode('utf-8'))
os.makedirs(dst, exist_ok=True)
out = s.replace('\n', '\r\n') if CRLF else s
open(os.path.join(dst, 'Main.xaml'), 'wb').write((b'\xef\xbb\xbf' if BOM else b'') + out.encode('utf-8'))

pjp = os.path.join(src, 'project.json')
if os.path.exists(pjp):
    import re
    pj = open(pjp, 'rb').read().decode('utf-8')
    mv = re.search(r'"projectVersion": "(\d+)\.(\d+)\.(\d+)"', pj)
    new = '%s.%s.%d' % (mv.group(1), mv.group(2), int(mv.group(3)) + 1)
    pj = pj[:mv.start()] + '"projectVersion": "%s"' % new + pj[mv.end():]
    open(os.path.join(dst, 'project.json'), 'wb').write(pj.encode('utf-8'))
    print('OK: Main.xaml, project.json', mv.group(0), '->', new)
else:
    print('OK: Main.xaml (project.json нет — версию поднять при публикации)')
