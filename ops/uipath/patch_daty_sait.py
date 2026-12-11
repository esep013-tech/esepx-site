#!/usr/bin/env python3
# «Диагностика поступлений и реализаций»: даты запрета изменения переключает САЙТ, а не робот напрямую через OData
# (решение Жанны 11.12.2026 10:01, карточка docs/tasks/2026-12-11-daty-zapreta-sait.md).
# Берёт Main.xaml, уже правленый patch_daty_zapreta.py (шаги «Даты запрета: запомнить и выключить (OData)» и «Даты запрета: вернуть как было (OData)»),
# и заменяет оба шага целиком: текст — нынешний ops/uipath/daty_zapreta.vb (robot-api daty_off / daty_restore), аргументы — inMode, inUrl, inName
# (без inUser / inPwd: пароль 1С для дат запрета роботу больше не нужен). Название, место, ContinueOnError и IdRef шагов — прежние.
# ЭАВР-файлы не трогает. Неожиданная разметка — остановка без записи. Шаги уже просят сайт — обновляет их текст до нынешнего daty_zapreta.vb;
# текст тот же — отказ (менять нечего).
# Запуск: python3 -I patch_daty_sait.py <Main.xaml> <куда записать Main.xaml>
import os, sys, xml.etree.ElementTree as ET
sys.dont_write_bytecode = True  # без __pycache__ в репозитории
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import patch_daty_zapreta as P  # noqa: E402

STEPS = ((P.MARK, 'off', 'InvokeCode_DZ_1', 'False'), (P.MARK2, 'restore', 'InvokeCode_DZ_2', 'True'))


def main(src, dst):
    code = open(P.VB, encoding='utf-8').read().rstrip('\n')
    if '\r' in code:
        P.stop('daty_zapreta.vb с переводами строк CRLF')
    if 'daty_off' not in code:
        P.stop('daty_zapreta.vb — прежний текст (без robot-api daty_off)')
    s, bom, crlf = P.read(src)
    orig = s
    el = P.elements(s)
    edits = []
    for title, mode, idref, cont in STEPS:
        hit = [e for e in el if e[0] == 'ui:InvokeCode' and P.attr(s, e, 'DisplayName') == title]
        if len(hit) != 1:
            P.stop('шаг «%s»: %d' % (title, len(hit)))
        e = hit[0]
        if P.attr(s, e, 'sap2010:WorkflowViewState.IdRef') != idref or P.attr(s, e, 'ContinueOnError') != cont:
            P.stop('шаг «%s» не тот, что ставил patch_daty_zapreta.py' % title)
        ind = s[s.rfind('\n', 0, e[1]) + 1:e[1]]
        if ind.strip():
            P.stop('перед шагом «%s» не только отступ' % title)
        edits.append((e[1], e[2], P.invoke(code, mode, title, idref, cont, ind, '')))
    for a, b, t in sorted(edits, reverse=True):
        s = s[:a] + t + s[b:]
    for w in ('x:Key="inPwd"', 'x:Key="inUser"', 'System.IO.File', 'odata/standard.odata'):
        n = sum(s[a:a + len(t)].count(w) for a, b, t in edits)
        if n:
            P.stop('после правки в шагах осталось «%s»' % w)
    if s == orig:
        P.stop('шаги уже с нынешним daty_zapreta.vb — менять нечего')
    ET.fromstring(s.encode('utf-8'))  # разметка цела
    P.write(dst, s, bom, crlf)
    print('Main.xaml: шаги «%s» и «%s» — через сайт (robot-api daty_off / daty_restore), без пароля 1С' % (P.MARK, P.MARK2))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_daty_sait.py <Main.xaml> <куда записать Main.xaml>')
    main(sys.argv[1], sys.argv[2])
