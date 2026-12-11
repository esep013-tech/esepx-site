#!/usr/bin/env python3
# «Проверкапостпулений»: без Telegram (решение Жанны 11.12.2026 08:19 — сообщения идут из кабинета; в роботе был открытый токен бота).
# Убирается только то, что относится к Telegram; остальная логика робота не меняется:
#   - Telegram Scope (Send Message) в начале и в конце блок-схемы: начало блок-схемы → следующий шаг, у шага цикла по фирмам
#     пропадает переход на Telegram Scope (на нём процесс и так заканчивался);
#   - Telegram Scope в Finally по фирме и If «Not TextMessage.Contains(…)» вокруг второго Telegram Scope (Else пустой);
#   - Assign ChatID = CurrentRow("Chat ID") и переменная ChatID (нужны были только Telegram);
#   - не связанная ни с чем цепочка шагов блок-схемы getUpdates → Deserialize JSON → … → sendMessage (HTTP Request с токеном
#     в адресе; в неё не ведёт ни одна стрелка) и её переменные telegramResponse, telegramJson, telegramBody, messageText,
#     FindCompanyName, найдено.
# TextMessage остаётся: его пишет Invoke Code и выводит Log Message.
# Запуск: python3 -I patch_bez_telegram_postupleniya.py <Main.xaml> <папка для результата>. Применять после patch_parol_1c.py
# (или до — порядок не важен). Значение токена скрипт не печатает. Любое неожиданное место — остановка без записи.
import os, re, sys, xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from patch_parol_1c import elements  # noqa: E402  (тот же разбор тегов)

TOKEN = re.compile(r'\d{6,}:[A-Za-z0-9_-]{30,}')


def stop(msg):
    sys.exit('Остановлено, файл не записан: ' + msg)


def main(src, dst):
    raw = open(src, 'rb').read()
    bom = raw.startswith(b'\xef\xbb\xbf')
    s = raw.decode('utf-8-sig')
    crlf = '\r\n' in s
    if crlf:
        s = s.replace('\r\n', '\n')
    if 'TelegramScope' not in s and 'api.telegram.org' not in s:
        sys.exit('Telegram в файле нет — правка не нужна')
    el = elements(s)
    tag = lambda k: s[el[k][1]:el[k][4]]
    attr = lambda k, a: (re.search(r'\s%s="([^"]*)"' % re.escape(a), tag(k)) or [None, None])[1]
    kids = lambda k: [j for j, e in enumerate(el) if e[3] == k]
    cut = []  # (начало, конец, замена)
    done = []

    def drop(k):
        a, b = el[k][1], el[k][2]
        ls = s.rfind('\n', 0, a) + 1
        if s[ls:a].strip() == '' and s[b:b + 1] == '\n':
            a, b = ls, b + 1
        cut.append((a, b, ''))

    root = [k for k, e in enumerate(el) if e[3] == 0 and e[0] == 'Flowchart']
    if len(root) != 1:
        stop('корень не Flowchart')
    fc = root[0]
    scopes = [k for k, e in enumerate(el) if e[0].endswith('TelegramScope')]
    flow_scopes = []
    for k in scopes:
        p = el[k][3]
        if el[p][0] == 'Sequence' and attr(p, 'DisplayName') == 'Finally':
            drop(k); done.append('Telegram Scope в Finally')
        elif el[p][0] == 'Sequence' and attr(p, 'DisplayName') == 'Then':
            i = el[el[p][3]][3]
            if el[i][0] != 'If' or not (attr(i, 'Condition') or '').startswith('[Not TextMessage.Contains('):
                stop('Telegram Scope в незнакомом If')
            els = [j for j in kids(i) if el[j][0] == 'If.Else']
            if els:
                inner = [j for j in kids(els[0]) if el[j][0] != 'sap:WorkflowViewStateService.ViewState']
                if len(inner) != 1 or el[inner[0]][0] != 'Sequence' or [j for j in kids(inner[0]) if 'ViewState' not in el[j][0]]:
                    stop('у If с Telegram Scope непустой Else')
            then_other = [j for j in kids(p) if j != k and 'ViewState' not in el[j][0]]
            if then_other:
                stop('в Then с Telegram Scope есть другие действия')
            drop(i); done.append('If «Not TextMessage.Contains» с Telegram Scope')
        elif el[p][0] == 'FlowStep':
            flow_scopes.append(p)
        else:
            stop('Telegram Scope в незнакомом месте: ' + el[p][0])

    refs_drop = set()
    # Telegram Scope — шаги блок-схемы
    start = [j for j in kids(fc) if el[j][0] == 'Flowchart.StartNode']
    for p in flow_scopes:
        name = attr(p, 'x:Name')
        nxt = [j for j in kids(p) if el[j][0] == 'FlowStep.Next']
        par = el[el[p][3]]
        if start and name and ('<x:Reference>%s</x:Reference>' % name) in s[el[start[0]][1]:el[start[0]][2]]:
            # первый шаг: начало → следующий шаг (ссылка), сам шаг убрать
            if len(nxt) != 1:
                stop('у первого Telegram Scope нет следующего шага')
            ref = re.fullmatch(r'\s*<x:Reference>(__ReferenceID\d+)</x:Reference>\s*', s[el[nxt[0]][4]:el[nxt[0]][2] - len('</FlowStep.Next>')])
            if not ref:
                stop('следующий шаг первого Telegram Scope — не ссылка')
            a = s.index('<x:Reference>', el[start[0]][1])
            b = s.index('</x:Reference>', a) + len('</x:Reference>')
            cut.append((a, b, '<x:Reference>%s</x:Reference>' % ref.group(1)))
            if el[p][3] != fc:
                stop('первый Telegram Scope не на верхнем уровне блок-схемы')
            drop(p); done.append('Telegram Scope в начале блок-схемы')
            refs_drop.add(name)
        elif par[0] == 'FlowStep.Next':
            if nxt:
                stop('после Telegram Scope в конце есть ещё шаги')
            drop(el[p][3]); done.append('Telegram Scope в конце блок-схемы')
            if name:
                refs_drop.add(name)
        else:
            stop('Telegram Scope — шаг в незнакомом месте')

    # не связанная цепочка getUpdates … sendMessage (шаг верхнего уровня без имени — в него не ведёт ни одна стрелка)
    chains = []
    for j in kids(fc):
        if el[j][0] != 'FlowStep' or attr(j, 'x:Name'):
            continue
        body = s[el[j][1]:el[j][2]]
        if 'api.telegram.org' in body:
            chains.append(j)
    if len(chains) != 1:
        stop('цепочка getUpdates найдена %d раз' % len(chains))
    ch = chains[0]
    body = s[el[ch][1]:el[ch][2]]
    names = re.findall(r'<FlowStep x:Name="(__ReferenceID\d+)"', body)
    outside = s[:el[ch][1]] + s[el[ch][2]:]
    for n in names:
        if n not in refs_drop:
            if len(re.findall(r'<x:Reference>%s</x:Reference>' % n, outside)) != 1:
                stop('на шаг %s цепочки getUpdates ссылаются ещё откуда-то' % n)
            refs_drop.add(n)
    for n in re.findall(r'<x:Reference>(__ReferenceID\d+)</x:Reference>', body):
        if n not in names:
            stop('цепочка getUpdates ведёт к шагу вне себя: ' + n)
    drop(ch); done.append('цепочка getUpdates → sendMessage (%d шагов)' % (len(names) + 1))

    # ссылки на убранные шаги в списке узлов блок-схемы
    for j in kids(fc):
        if el[j][0] == 'x:Reference' and s[el[j][4]:el[j][2] - len('</x:Reference>')] in refs_drop:
            drop(j)

    # Assign ChatID = CurrentRow("Chat ID")
    ac = [k for k, e in enumerate(el) if e[0] == 'Assign' and '>[ChatID]</OutArgument>' in s[e[1]:e[2]]]
    if len(ac) != 1 or 'CurrentRow(&quot;Chat ID&quot;)' not in s[el[ac[0]][1]:el[ac[0]][2]] and 'CurrentRow("Chat ID")' not in s[el[ac[0]][1]:el[ac[0]][2]]:
        stop('Assign ChatID найден %d раз или не тот' % len(ac))
    drop(ac[0]); done.append('Assign ChatID')

    cut.sort(key=lambda x: (x[0], x[1]), reverse=True)
    last = None
    for a, b, t in cut:
        if last is not None and b > last:
            stop('правки пересекаются')
        s = s[:a] + t + s[b:]
        last = a

    # переменные, которые больше нигде не используются
    for v in ('ChatID', 'telegramResponse', 'telegramJson', 'telegramBody', 'messageText', 'FindCompanyName', 'найдено'):
        pat = re.compile(r'\n[ \t]*<Variable x:TypeArguments="[^"]+"(?: Default="[^"]*")? Name="%s" />' % re.escape(v))
        m = pat.findall(s)
        if len(m) != 1:
            stop('переменная %s объявлена %d раз' % (v, len(m)))
        rest = pat.sub('', s)
        if re.search(r'(?<![\w])%s(?![\w])' % re.escape(v), rest):
            stop('переменная %s ещё используется' % v)
        s = rest
        done.append('переменная ' + v)

    for n in refs_drop:
        if re.search(r'\b%s\b' % n, s):
            stop('осталась ссылка на убранный шаг ' + n)
    if 'api.telegram.org' in s or TOKEN.search(s) or 'TelegramScope' in s.replace('xmlns', ''):
        stop('в файле остался Telegram или токен')
    ET.fromstring(s.encode('utf-8'))
    os.makedirs(dst, exist_ok=True)
    out = s.replace('\n', '\r\n') if crlf else s
    open(os.path.join(dst, 'Main.xaml'), 'wb').write((b'\xef\xbb\xbf' if bom else b'') + out.encode('utf-8'))
    print('\n'.join('убрано: ' + d for d in done))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_bez_telegram_postupleniya.py <Main.xaml> <папка для результата>')
    main(sys.argv[1], sys.argv[2])
