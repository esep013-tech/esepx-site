#!/usr/bin/env python3
# «Диагностика поступлений и реализаций»: робот больше НЕ переключает «Даты запрета изменения» и не просит об этом сайт
# (решение Жанны 11.12.2026 10:27, карточка docs/tasks/2026-12-11-daty-zapreta-sait.md: 1С не принимает запись констант дат запрета
# через OData — 405; «Роботу» — своя дата запрета 01.01.2000, её задаёт обработка «Подключение ESEP»; галочки клиента не трогаем).
# Берёт Main.xaml, правленый patch_daty_zapreta.py / patch_daty_sait.py, и удаляет оба шага целиком (с их строками):
#   «Даты запрета: запомнить и выключить (OData)» (IdRef InvokeCode_DZ_1) и «Даты запрета: вернуть как было (OData)» (InvokeCode_DZ_2).
# Остальное не трогает: клики дат запрета в «ЭАВР полученные/выданные» уже удалены patch_daty_zapreta.py, маска заголовка окна 1С
# (patch_title_mask.py) остаётся. Неожиданная разметка — остановка без записи; шагов уже нет — отказ (менять нечего).
# Запуск: python3 -I patch_daty_bez.py <Main.xaml> <куда записать Main.xaml>
import os, sys, xml.etree.ElementTree as ET
sys.dont_write_bytecode = True  # без __pycache__ в репозитории
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import patch_daty_zapreta as P  # noqa: E402  (разбор разметки, чтение/запись с BOM и CRLF)

STEPS = ((P.MARK, 'InvokeCode_DZ_1'), (P.MARK2, 'InvokeCode_DZ_2'))


def main(src, dst):
    s, bom, crlf = P.read(src)
    el = P.elements(s)
    cuts = []
    for title, idref in STEPS:
        hit = [e for e in el if e[0] == 'ui:InvokeCode' and P.attr(s, e, 'DisplayName') == title]
        if not hit:
            P.stop('шага «%s» нет — Main.xaml уже без шагов дат запрета' % title)
        if len(hit) != 1:
            P.stop('шаг «%s»: %d' % (title, len(hit)))
        e = hit[0]
        if P.attr(s, e, 'sap2010:WorkflowViewState.IdRef') != idref:
            P.stop('шаг «%s» не тот, что ставил patch_daty_zapreta.py' % title)
        a = s.rfind('\n', 0, e[1]) + 1
        if s[a:e[1]].strip():
            P.stop('перед шагом «%s» не только отступ' % title)
        b = e[2]
        if s[b:b + 1] == '\n':
            b += 1
        cuts.append((a, b))
    for a, b in sorted(cuts, reverse=True):
        s = s[:a] + s[b:]
    for w in ('InvokeCode_DZ_', 'daty_off', 'daty_restore', 'ESEP_DatyRun', P.MARK, P.MARK2):
        if w in s:
            P.stop('после правки в Main.xaml осталось «%s»' % w)
    ET.fromstring(s.encode('utf-8'))  # разметка цела
    P.write(dst, s, bom, crlf)
    print('Main.xaml: шаги «%s» и «%s» удалены — даты запрета робот и сайт не переключают' % (P.MARK, P.MARK2))


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('Запуск: python3 -I patch_daty_bez.py <Main.xaml> <куда записать Main.xaml>')
    main(sys.argv[1], sys.argv[2])
