#!/usr/bin/env python3
# Правка процесса UiPath «Статистика» (Main.xaml + project.json): «⟳ Сверить с госпорталами» — только реквизиты.
# Карточка docs/tasks/2026-12-08-stat-tolko-rekvizity.md; robot-api v30 отдаёт в firms у фирмы only_requisites.
# Запуск: python3 -I patch_stat_only_requisites.py <папка с исходным Main.xaml и project.json> <папка для результата>
# Исходник не меняется. Правка — текстовая (BOM, переводы строк и экранирование файла сохраняются), каждый якорь — ровно один раз.
import os, re, sys, xml.dom.minidom

src, dst = sys.argv[1], sys.argv[2]
raw = open(os.path.join(src, 'Main.xaml'), 'rb').read()
BOM = raw.startswith(b'\xef\xbb\xbf')
s = raw.decode('utf-8-sig')
CRLF = '\r\n' in s
if CRLF:
    s = s.replace('\r\n', '\n')
if 'ТолькоРеквизиты' in s:
    sys.exit('Main.xaml уже содержит правку (ТолькоРеквизиты)')

def once(anchor):
    n = s.count(anchor)
    if n != 1:
        sys.exit('якорь найден %d раз: %r' % (n, anchor[:120]))
    return s.index(anchor)

def after(anchor, text):
    global s
    i = once(anchor) + len(anchor)
    s = s[:i] + text + s[i:]

def before(anchor, text):
    global s
    i = once(anchor)
    s = s[:i] + text + s[i:]

def replace(anchor, text):
    global s
    once(anchor)
    s = s.replace(anchor, text)

COL = 'Только реквизиты'

# 1) «Кабинет: фирмы…» (InvokeCode_970, ответ robot-api firms разбирается JObject): столбец «Только реквизиты» в таблице фирм
#    = firm("only_requisites") (Boolean?; поля нет — старая функция — False). Кабинет недоступен — столбца нет, всё как раньше.
after('    If binCol Is Nothing Then&#xA;        Console.WriteLine(&quot;Кабинет ESEP: в файле паролей нет столбца БИН/ИИН — работаем по файлу&quot;)&#xA;        Return&#xA;    End If&#xA;',
      '    &#x27; 08.12.2026: «⟳ Сверить с госпорталами» (robot-api only_requisites) — только «Мой профиль», отчёты не проверяем; поля нет — False&#xA;'
      '    If Not t.Columns.Contains(&quot;' + COL + '&quot;) Then t.Columns.Add(&quot;' + COL + '&quot;, GetType(Boolean))&#xA;')
after('            задать(row, &quot;URL&quot;, If(f.Value(Of String)(&quot;onec_url&quot;), &quot;&quot;).Trim())&#xA;',
      '            row(&quot;' + COL + '&quot;) = f.Value(Of Boolean?)(&quot;only_requisites&quot;).GetValueOrDefault(False)&#xA;')
after('    t.AcceptChanges()&#xA;',
      '    If j.Value(Of String)(&quot;mode&quot;) = &quot;requisites&quot; Then Console.WriteLine(&quot;Кабинет ESEP: сверка с госпорталами — только реквизиты из «Мой профиль», отчёты не проверяем&quot;)&#xA;')

# 2) цикл по фирмам, Sequence «Текст»: переменная ТолькоРеквизиты и её значение из строки таблицы (после Multiple Assign)
after('<Sequence DisplayName="Текст" sap:VirtualizedContainerService.HintSize="560,6519" sap2010:WorkflowViewState.IdRef="Sequence_3">\n',
      '<Sequence.Variables>\n<Variable x:TypeArguments="x:Boolean" Name="ТолькоРеквизиты" />\n</Sequence.Variables>\n')
before('                  <TryCatch DisplayName="Try Catch" sap:VirtualizedContainerService.HintSize="526,6279" sap2010:WorkflowViewState.IdRef="TryCatch_1">',
       '<Assign DisplayName="Только реквизиты? (сверка с госпорталами)" sap2010:WorkflowViewState.IdRef="Assign_StatReqOnly"><Assign.To><OutArgument x:TypeArguments="x:Boolean">[ТолькоРеквизиты]</OutArgument></Assign.To>'
       '<Assign.Value><InArgument x:TypeArguments="x:Boolean">[CurrentRow.Table.Columns.Contains("' + COL + '") AndAlso Not IsDBNull(CurrentRow("' + COL + '")) AndAlso CBool(CurrentRow("' + COL + '"))]</InArgument></Assign.Value></Assign>\n')

# 3) новый сайт: после «Реквизиты: отправить в кабинет ESEP» — «Мои отчёты» … «Таблица не прочитана» только если не «только реквизиты»
i = once('DisplayName="Реквизиты: отправить в кабинет ESEP"')
j = s.index('</ui:InvokeCode>\n', i) + len('</ui:InvokeCode>\n')
s = s[:j] + ('<If Condition="[Not ТолькоРеквизиты]" DisplayName="Новый сайт: отчёты — кроме сверки с госпорталами (только реквизиты)" sap2010:WorkflowViewState.IdRef="If_StatReqOnly_1">\n'
             '<If.Then>\n<Sequence DisplayName="Мои отчёты" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_1">\n') + s[j:]
END_NEW = ('DisplayName="Таблица не прочитана — не писать «отчётов нет», остановить работу по фирме"><If.Then><Throw DisplayName="Ошибка чтения таблицы" '
           'Exception="[New System.Exception(ТекстСтр)]" /></If.Then></If>\n')
after(END_NEW,
      '</Sequence>\n</If.Then>\n<If.Else>\n<Sequence DisplayName="Только реквизиты" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_2">\n'
      '<ui:LogMessage DisplayName="Log Message" sap2010:WorkflowViewState.IdRef="LogMessage_StatReqOnly_1" Message="[&quot;Статистика: сверка с госпорталами — только реквизиты, «Мои отчёты» не открываем: &quot; &amp; НаименованиеКомпании]" />\n'
      '</Sequence>\n</If.Else>\n</If>\n')

# 4) старый сайт (профиля там нет): отчёты тоже только если не «только реквизиты»
#    начало ветки «Старый сайт» ищем сразу за блоком нового сайта (вставлен в п. 3)
k = once('<Sequence DisplayName="Только реквизиты" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_2">')
OLD_OPEN = '<If.Else>\n<Sequence DisplayName="Старый сайт">\n'
m = s.index(OLD_OPEN, k) + len(OLD_OPEN)
if s[s.index('</If>\n', k):m].count('<') > 6:
    sys.exit('старый сайт: неожиданная разметка после блока нового сайта')
s = s[:m] + ('<If Condition="[Not ТолькоРеквизиты]" DisplayName="Старый сайт: отчёты — кроме сверки с госпорталами (только реквизиты)" sap2010:WorkflowViewState.IdRef="If_StatReqOnly_2">\n'
             '<If.Then>\n<Sequence DisplayName="Мои отчёты (старый сайт)" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_3">\n') + s[m:]
OLD_END = '</uix:NGetText>\n</Sequence>\n</If.Else>\n</If>\n<ui:LogMessage DisplayName="Log Message" sap:VirtualizedContainerService.HintSize="488,175" sap2010:WorkflowViewState.IdRef="LogMessage_3"'
p = once(OLD_END) + len('</uix:NGetText>\n')
s = s[:p] + ('</Sequence>\n</If.Then>\n<If.Else>\n<Sequence DisplayName="Только реквизиты (старый сайт)" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_4">\n'
             '<ui:LogMessage DisplayName="Log Message" sap2010:WorkflowViewState.IdRef="LogMessage_StatReqOnly_2" Message="[&quot;Статистика: сверка с госпорталами — только реквизиты, на старом сайте профиля нет — отчёты не проверяем: &quot; &amp; НаименованиеКомпании]" />\n'
             '</Sequence>\n</If.Else>\n</If>\n') + s[p:]

# 5) разбор таблицы и отправка status stat_check / event (LogMessage_3 … LogMessage_4) — только если не «только реквизиты»:
#    без них прежний отчёт и отметка «проверено» в кабинете остаются
a = once('<ui:LogMessage DisplayName="Log Message" sap:VirtualizedContainerService.HintSize="488,175" sap2010:WorkflowViewState.IdRef="LogMessage_3"')
b = once('<If Condition="[НовыйСайт]" DisplayName="Выход: новый или старый сайт">')
blk = s[a:b]
if 'LogMessage_4' not in blk or blk.count('<ui:InvokeCode ') != 1 or 'x:Key="СообщСтатОтч"' not in blk:
    sys.exit('блок отчётов (LogMessage_3 … LogMessage_4): неожиданная разметка')
s = s[:a] + ('<If Condition="[Not ТолькоРеквизиты]" DisplayName="Отчёты в кабинет ESEP (status, event) — кроме сверки с госпорталами" sap2010:WorkflowViewState.IdRef="If_StatReqOnly_3">\n'
             '<If.Then>\n<Sequence DisplayName="Отчёты в кабинет" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_5">\n') + blk + '</Sequence>\n</If.Then>\n</If>\n' + s[b:]

# 6) Finally: «Собрать по чатам» (без отчётов посчитал бы фирму ошибкой и отправил error) — только если не «только реквизиты»
#    или была ошибка (Catch записал её в СообщСтатОтч); иначе — строка «🗂 фирма» в сводку
c = once('<ui:InvokeCode ContinueOnError="{x:Null}" Code="\' Собрать по чатам')
c = s.rindex('\n', 0, c) + 1
d = s.index('</ui:InvokeCode>\n', c) + len('</ui:InvokeCode>\n')
s = s[:c] + ('<If Condition="[Not ТолькоРеквизиты OrElse Not String.IsNullOrWhiteSpace(СообщСтатОтч)]" DisplayName="Собрать по чатам — кроме сверки с госпорталами без ошибки" sap2010:WorkflowViewState.IdRef="If_StatReqOnly_4">\n'
             '<If.Then>\n<Sequence DisplayName="Собрать" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_6">\n') + s[c:d] + (
             '</Sequence>\n</If.Then>\n<If.Else>\n<Sequence DisplayName="Только реквизиты — строка в сводку" sap2010:WorkflowViewState.IdRef="Sequence_StatReqOnly_7">\n'
             '<Assign DisplayName="Сводка: только реквизиты" sap2010:WorkflowViewState.IdRef="Assign_StatReqOnly_2"><Assign.To><OutArgument x:TypeArguments="x:String">[ИтогСтат]</OutArgument></Assign.To>'
             '<Assign.Value><InArgument x:TypeArguments="x:String">[If(ИтогСтат, "") &amp; "🗂 " &amp; If(НаименованиеКомпании, "").Trim() &amp; vbLf &amp; If(String.IsNullOrWhiteSpace(СрокЭцп), "", СрокЭцп &amp; vbLf)]</InArgument></Assign.Value></Assign>\n'
             '</Sequence>\n</If.Else>\n</If>\n') + s[d:]

# 7) «Сводка для меня»: фирмы «только реквизиты» (🗂) — отдельной строкой, в «фирм: N» считаются
replace('Dim всего As Integer = rep.Count + cnd.Count + ok.Count + bad.Count&#xA;',
        'Dim rq = lines.FindAll(Function(x) x.StartsWith(&quot;🗂&quot;))&#xA;Dim всего As Integer = rep.Count + cnd.Count + ok.Count + bad.Count + rq.Count&#xA;')
after('sb.AppendLine(&quot;❗ Не удалось: &quot; &amp; bad.Count.ToString())&#xA;',
      'If rq.Count &gt; 0 Then sb.AppendLine(&quot;🗂 Только реквизиты (сверка с госпорталами): &quot; &amp; rq.Count.ToString())&#xA;')
before('If bad.Count &gt; 0 Then&#xA;',
       'If rq.Count &gt; 0 Then&#xA;    sb.AppendLine() : sb.AppendLine(&quot;🗂 Только реквизиты, отчёты не проверялись:&quot;)&#xA;    For Each x In rq : sb.AppendLine(&quot;• &quot; &amp; cut(x)) : Next&#xA;End If&#xA;')

# проверки: XML разбирается, IdRef уникальны, у выражений [..] сбалансированы скобки и кавычки
xml.dom.minidom.parseString(s.encode('utf-8'))
ids = re.findall(r'WorkflowViewState\.IdRef="([^"]+)"', s)
dup = sorted({x for x in ids if ids.count(x) > 1})
if dup:
    sys.exit('повторяются IdRef: %s' % dup)
def vb_ok(expr):
    t = re.sub(r'"(?:[^"]|"")*"', '""', expr)   # строки VB ("" внутри — кавычка)
    if t.count('"') % 2:
        return False
    return t.count('(') == t.count(')')
import html
bad = []
for e in re.findall(r'\[([^\[\]]*(?:\[[^\[\]]*\][^\[\]]*)*)\]', html.unescape(s)):
    if 'ТолькоРеквизиты' in e or 'Только реквизиты' in e or 'ИтогСтат' in e:
        if not vb_ok(e):
            bad.append(e)
if bad:
    sys.exit('выражения: %s' % bad)

os.makedirs(dst, exist_ok=True)
out = s.replace('\n', '\r\n') if CRLF else s
open(os.path.join(dst, 'Main.xaml'), 'wb').write((b'\xef\xbb\xbf' if BOM else b'') + out.encode('utf-8'))

# project.json: projectVersion +1 (последняя часть), остальное — байт в байт
pj = open(os.path.join(src, 'project.json'), 'rb').read().decode('utf-8')
mv = re.search(r'"projectVersion": "(\d+)\.(\d+)\.(\d+)"', pj)
new = '%s.%s.%d' % (mv.group(1), mv.group(2), int(mv.group(3)) + 1)
pj = pj[:mv.start()] + '"projectVersion": "%s"' % new + pj[mv.end():]
open(os.path.join(dst, 'project.json'), 'wb').write(pj.encode('utf-8'))
print('OK: Main.xaml, project.json', mv.group(0), '->', new)
