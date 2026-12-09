#!/usr/bin/env python3
# Уход с Яндекс.Диска (решение Жанны 09.12.2026): в Main.xaml робота UiPath чтение Access «Список партнеров»
# (Connect to Database OleDb … Database1.accdb → Execute Query «SELECT * FROM [Список партнеров]» → Disconnect)
# заменяется одним Invoke Workflow File «Хранилище ЭЦП.xaml» с тем же выходным DataTable. Больше ничего не меняется.
# Роботы: «Мониторинг КН», «Статистика», «Диагностика поступлений и реализаций». Карточка docs/tasks/2026-12-09-ecp-tolko-kabinet.md.
# Запуск: python3 -I patch_ecp_hranilishche.py <исходный Main.xaml> <папка для результата>
# В папку результата: Main.xaml (правленый) и копия «Хранилище ЭЦП.xaml» (рядом со скриптом). Исходник не меняется.
# Правка — текстовая (BOM, переводы строк и экранирование файла сохраняются); любое неожиданное место — остановка без записи.
import html, os, re, shutil, sys, xml.dom.minidom

HERE = os.path.dirname(os.path.abspath(__file__))
VAULT = 'Хранилище ЭЦП.xaml'

src, dst = sys.argv[1], sys.argv[2]
raw = open(src, 'rb').read()
BOM = raw.startswith(b'\xef\xbb\xbf')
s = raw.decode('utf-8-sig')
CRLF = '\r\n' in s
if CRLF:
    s = s.replace('\r\n', '\n')
if VAULT in s:
    sys.exit('Main.xaml уже читает «%s» — правка не нужна' % VAULT)


def stop(msg):
    sys.exit('Остановлено, файл не записан: ' + msg)


def tags(text):
    """Все теги файла по порядку: (вид, имя, начало, конец). Вид: open / close / empty. Кавычки в атрибутах учитываются."""
    out, i, n = [], 0, len(text)
    while True:
        i = text.find('<', i)
        if i < 0:
            return out
        if text.startswith('<!--', i):
            i = text.index('-->', i) + 3
            continue
        if text.startswith('<?', i):
            i = text.index('?>', i) + 2
            continue
        j, q = i + 1, None
        while j < n:
            c = text[j]
            if q:
                if c == q:
                    q = None
            elif c in '"\'':
                q = c
            elif c == '>':
                break
            j += 1
        body = text[i + 1:j]
        if body.startswith('/'):
            out.append(('close', body[1:].strip(), i, j + 1))
        else:
            name = re.match(r'[^\s/>]+', body).group(0)
            out.append(('empty' if body.endswith('/') else 'open', name, i, j + 1))
        i = j + 1


def elements(text):
    """Элементы: (имя, начало, конец, индекс родителя) — по парам тегов."""
    res, stack = [], []
    for kind, name, a, b in tags(text):
        if kind == 'open':
            stack.append(len(res))
            res.append([name, a, None, stack[-2] if len(stack) > 1 else None])
        elif kind == 'empty':
            res.append([name, a, b, stack[-1] if stack else None])
        else:
            k = stack.pop()
            if res[k][0] != name:
                stop('разметка не сходится: <%s> закрыт </%s>' % (res[k][0], name))
            res[k][2] = b
    return res


def find(name, attr=None):
    """Индексы элементов с этим именем (и подстрокой в открывающем теге)."""
    el = elements(s)
    return el, [k for k, e in enumerate(el) if e[0] == name and (attr is None or attr in s[e[1]:s.index('>', e[1])])]


def cut(a, b, text=''):
    """Заменить s[a:b]; при удалении целой строки убрать и её отступ с переводом строки."""
    global s
    if not text:
        ls = s.rfind('\n', 0, a) + 1
        if s[ls:a].strip() == '' and s[b:b + 1] == '\n':
            a, b = ls, b + 1
    s = s[:a] + text + s[b:]


# 1) переменная подключения к Access — убрать (после правки она не нужна; тип ui:DatabaseConnection — из пакета Database)
el, ks = find('Variable', 'x:TypeArguments="ui:DatabaseConnection"')
if len(ks) != 1:
    stop('переменная ui:DatabaseConnection найдена %d раз' % len(ks))
v = el[ks[0]]
CONN = re.search(r'Name="([^"]+)"', s[v[1]:v[2]]).group(1)
cut(v[1], v[2])

# 2) Execute Query «SELECT * FROM [Список партнеров]» — запомнить выходную таблицу
el, ks = find('ui:ExecuteQuery')
if len(ks) != 1:
    stop('Execute Query найден %d раз' % len(ks))
q = el[ks[0]]
qtag = s[q[1]:s.index('>', q[1])]
if 'Список партнеров' not in qtag or ('ExistingDbConnection="[%s]"' % CONN) not in qtag:
    stop('Execute Query не тот: ' + qtag[:200])
TABLE = re.search(r'DataTable="\[([^\]]+)\]"', qtag).group(1)

INVOKE = ('<ui:InvokeWorkflowFile ArgumentsVariable="{x:Null}" DisplayName="Хранилище ЭЦП - Invoke Workflow File (Хранилище ЭЦП.xaml)" '
          'sap2010:WorkflowViewState.IdRef="InvokeWorkflowFile_EcpVault" UnSafe="False" WorkflowFileName="' + VAULT + '">\n'
          '{i}  <ui:InvokeWorkflowFile.Arguments>\n'
          '{i}    <InArgument x:TypeArguments="x:String" x:Key="in_БИН">[""]</InArgument>\n'
          '{i}    <InArgument x:TypeArguments="x:Boolean" x:Key="in_Непроверенный">[False]</InArgument>\n'
          '{i}    <OutArgument x:TypeArguments="sd:DataTable" x:Key="ТаблицаЭЦП">[' + TABLE + ']</OutArgument>\n'
          '{i}  </ui:InvokeWorkflowFile.Arguments>\n'
          '{i}</ui:InvokeWorkflowFile>')

# 3) Connect to Database (OleDb, Access) → Invoke Workflow File «Хранилище ЭЦП.xaml» на том же месте
el, ks = find('ui:DatabaseConnect')
if len(ks) != 1:
    stop('Connect to Database найден %d раз' % len(ks))
c = el[ks[0]]
ctag = s[c[1]:s.index('>', c[1])]
if 'OleDb' not in ctag or ('DatabaseConnection="[%s]"' % CONN) not in ctag:
    stop('Connect to Database не тот: ' + ctag[:200])
ind = re.match(r'[ \t]*', s[s.rfind('\n', 0, c[1]) + 1:]).group(0)
cut(c[1], c[2], INVOKE.replace('{i}', ind))
done = ['Connect to Database (Access, OleDb) → Invoke Workflow File «%s» → %s' % (VAULT, TABLE)]

# 4) Execute Query — убрать. В последовательности — просто строка; если это шаг блок-схемы (FlowStep) — шаг убирается,
#    следующий шаг встаёт на его место, ссылка на убранный шаг из списка узлов блок-схемы удаляется.
el, ks = find('ui:ExecuteQuery')
q = el[ks[0]]
par = el[q[3]]
if par[0] == 'FlowStep':
    ftag = s[par[1]:s.index('>', par[1])]
    fname = re.search(r'x:Name="([^"]+)"', ftag)
    kids = [k for k, e in enumerate(el) if e[3] == q[3]]
    nxt = [k for k in kids if el[k][0] == 'FlowStep.Next']
    other = [el[k][0] for k in kids if el[k][0] not in ('FlowStep.Next', 'ui:ExecuteQuery', 'sap:WorkflowViewStateService.ViewState')]
    if not fname or len(nxt) != 1 or other:
        stop('шаг блок-схемы с Execute Query устроен неожиданно')
    inner = [k for k, e in enumerate(el) if e[3] == nxt[0]]
    if len(inner) != 1 or el[inner[0]][0] != 'FlowStep':
        stop('у шага с Execute Query нет одного следующего шага')
    g = el[inner[0]]
    gname = re.search(r'x:Name="([^"]+)"', s[g[1]:s.index('>', g[1])])
    if not gname:
        stop('у следующего шага нет x:Name')
    gtext = s[g[1]:g[2]]
    gind = re.match(r'[ \t]*', s[s.rfind('\n', 0, g[1]) + 1:]).group(0)
    find_ind = re.match(r'[ \t]*', s[s.rfind('\n', 0, par[1]) + 1:]).group(0)
    shift = len(gind) - len(find_ind)
    if shift > 0:
        gtext = re.sub('\n' + ' ' * shift, '\n', gtext)
    ref = '<x:Reference>%s</x:Reference>' % fname.group(1)
    cut(par[1], par[2], gtext)
    # ссылки на убранный шаг: в списке узлов блок-схемы — удалить; в другом месте (чей-то «следующий») — на следующий шаг
    while ref in s:
        el = elements(s)
        k = next(k for k, e in enumerate(el) if e[0] == 'x:Reference' and s[e[1]:e[2]] == ref)
        if el[el[k][3]][0] in ('Flowchart', 'Flowchart.Nodes'):   # прямо в Flowchart — это тоже список узлов
            cut(el[k][1], el[k][2])
        else:
            cut(el[k][1], el[k][2], '<x:Reference>%s</x:Reference>' % gname.group(1))
    done.append('Execute Query «SELECT * FROM [Список партнеров]» — убран шаг блок-схемы %s, следующий шаг %s встал на его место'
                % (fname.group(1), gname.group(1)))
else:
    m = re.search(r'DisplayName="([^"]*)"', s[par[1]:s.index('>', par[1])])
    cut(q[1], q[2])
    done.append('Execute Query «SELECT * FROM [Список партнеров]» — убран (внутри «%s»)' % (m.group(1) if m else par[0]))

# 5) Disconnect from Database — убрать
el, ks = find('ui:DatabaseDisconnect')
for k in reversed(ks):
    e = el[k]
    if ('DatabaseConnection="[%s]"' % CONN) not in s[e[1]:e[2]]:
        stop('Disconnect from Database не тот')
    cut(e[1], e[2])
if ks:
    done.append('Disconnect from Database — убран')

# 6) последовательность, в которой было подключение к Access, — по-новому
if s.count('DisplayName="Подключение к базе Access"') == 1:
    s = s.replace('DisplayName="Подключение к базе Access"', 'DisplayName="Хранилище ЭЦП"')
    done.append('последовательность «Подключение к базе Access» → «Хранилище ЭЦП»')

# 7) тексты: что уходит в кабинет — понятно пользователю (названия как в кабинете), в журнале робота — «хранилище ЭЦП» вместо Access
#    (просьба Жанны через ведущую сессию 09.12.2026). Кавычки внутри кода — &quot;, амперсанд — &amp; (текст атрибута Code).
WHERE = '«Мои фирмы» → фирма → «Настройки фирмы» → «ЭЦП»'
TEXTS = [
    # «Мониторинг КН», «Статистика» → кабинет (action error)
    ('&quot;Нет ЭЦП в файле паролей на компьютере ESEP (Access «Список партнеров», БИН/ИИН &quot; &amp; kv.Key &amp; &quot;, «Путь к эцп») — фирма пропущена.&quot;',
     '&quot;Нет ключа ЭЦП у ESEP — фирма пропущена. Загрузите ключ ЭЦП в кабинет: ' + WHERE + '.&quot;'),
    # «Диагностика поступлений и реализаций» → кабинет (action error)
    ('&quot;Синхронизация с ИС ЭСФ: фирмы нет в файле паролей на компьютере ESEP (Access «Список партнеров», БИН/ИИН &quot; &amp; kv.Key &amp; &quot;) или не заполнен «Путь к эцп» — фирма пропущена.&quot;',
     '&quot;Синхронизация с ИС ЭСФ: нет ключа ЭЦП у ESEP — фирма пропущена. Загрузите ключ ЭЦП в кабинет: ' + WHERE + '.&quot;'),
    ('&quot;ошибка и на втором круге — проверьте ЭЦП фирмы в базе Access (Путь к эцп, Пароль ЭЦП) и вход в 1С. &quot;',
     '&quot;ошибка и на втором круге — проверьте вход в 1С; если ключ ЭЦП не подошёл — загрузите действующий ключ ЭЦП в кабинет: ' + WHERE + '. &quot;'),
    # журнал робота (Output), в кабинет не уходит
    ('список фирм не получен — работаем по файлу паролей.', 'список фирм не получен — работаем по хранилищу ЭЦП.'),
    ('в файле паролей нет столбца БИН/ИИН — работаем по файлу', 'в хранилище ЭЦП нет столбца БИН/ИИН — работаем по хранилищу'),
    ('нет ЭЦП в файле паролей — ', 'нет ключа ЭЦП в хранилище — '),
    (', с ЭЦП в файле паролей ', ', с ключом ЭЦП в хранилище '),
    (' (строк в файле было ', ' (строк в хранилище было '),
    ('нет БИН в Access — ', 'нет БИН в хранилище ЭЦП — '),
]
for old, new in TEXTS:
    n = s.count(old)
    if n:
        s = s.replace(old, new)
        done.append('текст ×%d: «%s» → «%s»' % (n, old.replace('&quot;', '"').replace('&amp;', '&'), new.replace('&quot;', '"').replace('&amp;', '&')))
for bad in ('Access «Список партнеров», БИН/ИИН', 'в базе Access', 'в файле паролей на компьютере ESEP'):
    if bad in s:
        stop('текст для кабинета не заменён (другая версия робота?): «%s»' % bad)

# 8) столбцы: всё, к чему робот обращается по имени в строках таблицы (CurrentRow("…"), row("…"), Filter/Sort Data Table), должно быть
#    среди столбцов «Хранилище ЭЦП.xaml» — или робот добавляет/проверяет столбец сам (Columns.Add / Columns.Contains). Иначе робот упадёт
#    на первой фирме («Column '…' does not belong to table») — остановка.
vx = xml.dom.minidom.parse(os.path.join(HERE, VAULT)).getElementsByTagName('ui:InvokeCode')[0].getAttribute('Code')
VCOLS = {c.lower() for c in re.findall(r'"([^"]+)"', re.search(r'Dim cols As String\(\) = \{([^}]*)\}', vx).group(1))}
u = html.unescape(s)
own = {c.lower() for c in re.findall(r'Columns\.(?:Add|Contains)\("([^"]+)"', u)}
need = set(re.findall(r'\b(?:CurrentRow|row|r|nr)\("([^"]+)"\)', u))
need |= set(re.findall(r'<ui:FilterOperationArgument\.Column>\s*<InArgument[^>]*>\["([^"]+)"\]', u))
need |= set(re.findall(r'<ui:SortDataTable [^>]*ColumnName="([^"]+)"', u))
miss = sorted(c for c in need if c.lower() not in VCOLS and c.lower() not in own)
if miss:
    stop('робот обращается к столбцам, которых нет в «%s»: %s — добавьте их в cols' % (VAULT, ', '.join(miss)))

# 9) проверки
if CONN in s:
    stop('переменная %s ещё используется' % CONN)
for bad in ('accdb', 'OleDb', 'OLEDB', 'YandexDisk', 'Database1', 'DatabaseConnect', 'ExecuteQuery', 'DatabaseDisconnect',
            'ui:DatabaseConnection', 'Список партнеров]"'):
    if bad.lower() in s.lower():
        stop('после правки осталось «%s»' % bad)
if s.count('WorkflowFileName="' + VAULT + '"') != 1:
    stop('Invoke Workflow File «%s» не один' % VAULT)
el = elements(s)
for k, e in enumerate(el):
    if e[0] in ('Flowchart', 'Flowchart.Nodes'):
        refs = [s[x[1]:x[2]] for x in el if x[3] == k and x[0] == 'x:Reference']
        if len(refs) != len(set(refs)):
            stop('в списке узлов блок-схемы шаг повторяется')
names = set(re.findall(r'x:Name="([^"]+)"', s))
for r in re.findall(r'<x:Reference>([^<]+)</x:Reference>', s):
    if r not in names:
        stop('ссылка на несуществующий шаг: ' + r)
try:
    xml.dom.minidom.parseString(s.encode('utf-8'))
except Exception as ex:
    stop('XML не разбирается: %s' % ex)

os.makedirs(dst, exist_ok=True)
out = s.replace('\n', '\r\n') if CRLF else s
open(os.path.join(dst, 'Main.xaml'), 'wb').write((b'\xef\xbb\xbf' if BOM else b'') + out.encode('utf-8'))
shutil.copyfile(os.path.join(HERE, VAULT), os.path.join(dst, VAULT))
print('Готово: %s → %s' % (src, dst))
for d in done:
    print('  - ' + d)
left = sorted(set(n for n in re.findall(r'[\wА-Яа-яЁё]*Access[\wА-Яа-яЁё]*', s)))
if left:
    print('  слово Access осталось (имена переменных и тексты, работе не мешает): ' + ', '.join(left))
