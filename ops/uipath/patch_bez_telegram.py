#!/usr/bin/env python3
# Роботы UiPath без Telegram (решения Жанны 11.12.2026: все сообщения идут из кабинета; в роботах был открытый токен бота и Chat ID).
# Сделано для «Проверкапостпулений» и «Доверенности выданные». Убирается только то, что относится к Telegram; остальная логика не меняется:
#   - Telegram Scope (Send Message) в последовательностях; If, у которого после этого не осталось действий ни в Then, ни в Else;
#   - Telegram Scope — шаг блок-схемы: в начале — начало блок-схемы переходит на следующий шаг; в конце — у предыдущего шага
#     пропадает переход на него (на нём процесс и так заканчивался);
#   - не связанная ни с чем цепочка шагов блок-схемы с HTTP Request на api.telegram.org (getUpdates → … → sendMessage; в неё не ведёт
#     ни одна стрелка) — только в «Проверкапостпулений»;
#   - Assign / Multiple Assign ChatID = CurrentRow("Chat ID");
#   - переменные ChatID, telegramResponse, telegramJson, telegramBody, messageText, FindCompanyName, найдено — только если они
#     использовались в убранном и больше нигде (messageText в «Доверенностях» остаётся: его пишет и выводит робот).
# Запуск: python3 -I patch_bez_telegram.py <Main.xaml> <папка для результата>. Порядок с patch_parol_1c.py не важен.
# Значение токена скрипт не печатает. Любое неожиданное место — остановка без записи.
import os, re, sys, xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from patch_parol_1c import elements  # noqa: E402  (тот же разбор тегов)

TOKEN = re.compile(r'\d{6,}:[A-Za-z0-9_-]{30,}')
VARS = ('ChatID', 'telegramResponse', 'telegramJson', 'telegramBody', 'messageText', 'FindCompanyName', 'найдено')
NOACT = ('sap:WorkflowViewStateService.ViewState', 'Sequence.Variables', 'sap2010:WorkflowViewState.IdRef')


def stop(msg):
    sys.exit('Остановлено, файл не записан: ' + msg)


def uses(s, v):
    return len(re.findall(r'(?<![\w])%s(?![\w])' % re.escape(v), s)) - len(re.findall(r' Name="%s"' % re.escape(v), s))


def main(src, dst):
    raw = open(src, 'rb').read()
    bom = raw.startswith(b'\xef\xbb\xbf')
    s = raw.decode('utf-8-sig')
    crlf = '\r\n' in s
    if crlf:
        s = s.replace('\r\n', '\n')
    if 'TelegramScope' not in s and 'api.telegram.org' not in s:
        sys.exit('Telegram в файле нет — правка не нужна')
    before = {v: uses(s, v) for v in VARS}
    el = elements(s)
    tag = lambda k: s[el[k][1]:el[k][4]]
    attr = lambda k, a: (re.search(r'\s%s="([^"]*)"' % re.escape(a), tag(k)) or [None, None])[1]
    kids = lambda k: [j for j, e in enumerate(el) if e[3] == k]
    acts = lambda k: [j for j in kids(k) if el[j][0] not in NOACT]
    dropped = set()   # элементы, которые убираются целиком
    repl = []         # (начало, конец, текст) — замены
    done = []

    root = [k for k, e in enumerate(el) if e[3] == 0 and e[0] == 'Flowchart']
    if len(root) != 1:
        stop('корень не Flowchart')
    fc = root[0]
    start = [j for j in kids(fc) if el[j][0] == 'Flowchart.StartNode']
    refs_drop = set()

    for k in [k for k, e in enumerate(el) if e[0].endswith(':TelegramScope')]:
        p = el[k][3]
        if el[p][0] == 'Sequence':
            dropped.add(k); done.append('Telegram Scope в «%s»' % attr(p, 'DisplayName'))
        elif el[p][0] == 'FlowStep':
            name = attr(p, 'x:Name')
            nxt = [j for j in kids(p) if el[j][0] == 'FlowStep.Next']
            if start and name and ('<x:Reference>%s</x:Reference>' % name) in s[el[start[0]][1]:el[start[0]][2]]:
                if el[p][3] != fc or len(nxt) != 1:
                    stop('первый Telegram Scope устроен неожиданно')
                ref = re.fullmatch(r'\s*<x:Reference>(__ReferenceID\d+)</x:Reference>\s*', s[el[nxt[0]][4]:el[nxt[0]][2] - len('</FlowStep.Next>')])
                if not ref:
                    stop('следующий шаг первого Telegram Scope — не ссылка')
                a = s.index('<x:Reference>', el[start[0]][1])
                repl.append((a, s.index('</x:Reference>', a) + len('</x:Reference>'), '<x:Reference>%s</x:Reference>' % ref.group(1)))
                dropped.add(p); refs_drop.add(name); done.append('Telegram Scope в начале блок-схемы')
            elif el[el[p][3]][0] == 'FlowStep.Next' and not nxt:
                dropped.add(el[p][3]); done.append('Telegram Scope в конце блок-схемы')
                if name:
                    refs_drop.add(name)
            else:
                stop('Telegram Scope — шаг в незнакомом месте')
        else:
            stop('Telegram Scope в незнакомом месте: ' + el[p][0])

    # If, где не осталось действий (повторять, пока что-то убирается: внутренний If пустеет раньше внешнего)
    def gone(k):
        while k is not None:
            if k in dropped:
                return True
            k = el[k][3]
        return False

    def empty_branch(b):
        for j in acts(b):
            if gone(j):
                continue
            if el[j][0] == 'Sequence' and all(gone(x) for x in acts(j)):
                continue
            return False
        return True

    changed = True
    while changed:
        changed = False
        for k, e in enumerate(el):
            if e[0] != 'If' or gone(k):
                continue
            br = [j for j in kids(k) if el[j][0] in ('If.Then', 'If.Else')]
            touched = any(gone(x) for j in br for x in range(len(el)) if el[x][1] > el[j][1] and el[x][2] and el[x][2] <= el[j][2] and x in dropped)
            if touched and all(empty_branch(j) for j in br):
                dropped.add(k); changed = True; done.append('If «%s» без действий' % (attr(k, 'Condition') or '')[1:60])

    # не связанная цепочка с api.telegram.org (шаг верхнего уровня без имени)
    chains = [j for j in kids(fc) if el[j][0] == 'FlowStep' and not attr(j, 'x:Name') and 'api.telegram.org' in s[el[j][1]:el[j][2]]]
    for ch in chains:
        body = s[el[ch][1]:el[ch][2]]
        names = re.findall(r'<FlowStep x:Name="(__ReferenceID\d+)"', body)
        outside = s[:el[ch][1]] + s[el[ch][2]:]
        for n in names:
            if len(re.findall(r'<x:Reference>%s</x:Reference>' % n, outside)) != 1:
                stop('на шаг %s цепочки Telegram ссылаются ещё откуда-то' % n)
            refs_drop.add(n)
        for n in re.findall(r'<x:Reference>(__ReferenceID\d+)</x:Reference>', body):
            if n not in names:
                stop('цепочка Telegram ведёт к шагу вне себя: ' + n)
        dropped.add(ch); done.append('цепочка getUpdates → sendMessage (%d шагов)' % (len(names) + 1))
    if 'api.telegram.org' in s and not chains:
        stop('api.telegram.org вне отдельной цепочки')

    for j in kids(fc):
        if el[j][0] == 'x:Reference' and s[el[j][4]:el[j][2] - len('</x:Reference>')] in refs_drop:
            dropped.add(j)

    # ChatID = CurrentRow("Chat ID") — Assign или строка Multiple Assign
    for k, e in enumerate(el):
        if (e[0] == 'Assign' or e[0].endswith(':AssignOperation')) and not gone(k):
            body = s[e[1]:e[2]]
            if re.search(r'>\[ChatID\]</OutArgument>', body):
                if 'Chat ID' not in body:
                    stop('ChatID присваивается не из «Chat ID»')
                dropped.add(k); done.append('присвоение ChatID')

    cuts = [(el[k][1], el[k][2], '') for k in dropped if not gone(el[k][3])]
    edits = []
    for a, b, t in cuts:
        ls = s.rfind('\n', 0, a) + 1
        if s[ls:a].strip() == '' and s[b:b + 1] == '\n':
            a, b = ls, b + 1
        edits.append((a, b, t))
    edits += repl
    edits.sort(key=lambda x: (x[0], x[1]), reverse=True)
    last = None
    for a, b, t in edits:
        if last is not None and b > last:
            stop('правки пересекаются')
        s = s[:a] + t + s[b:]
        last = a

    for v in VARS:
        if before[v] > 0 and uses(s, v) == 0:
            pat = re.compile(r'\n[ \t]*<Variable x:TypeArguments="[^"]+"(?: Default="[^"]*")? Name="%s" />' % re.escape(v))
            if len(pat.findall(s)) != 1:
                stop('переменная %s объявлена не один раз' % v)
            s = pat.sub('', s)
            done.append('переменная ' + v)

    for n in refs_drop:
        if re.search(r'\b%s\b' % n, s):
            stop('осталась ссылка на убранный шаг ' + n)
    if 'api.telegram.org' in s or TOKEN.search(s) or re.search(r'<\w+:TelegramScope', s):
        stop('в файле остался Telegram или токен')
    ET.fromstring(s.encode('utf-8'))
    os.makedirs(dst, exist_ok=True)
    out = s.replace('\n', '\r\n') if crlf else s
    open(os.path.join(dst, 'Main.xaml'), 'wb').write((b'\xef\xbb\xbf' if bom else b'') + out.encode('utf-8'))
    print('\n'.join('убрано: ' + d for d in done))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_bez_telegram.py <Main.xaml> <папка для результата>')
    main(sys.argv[1], sys.argv[2])
