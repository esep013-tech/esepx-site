// Справочник банков РК: код банка в ИИК (IBAN KZ, 5–7-й знаки) → БИК (SWIFT) и название.
// Одно место для всех роботов (решение Жанны 01.12.2026 «одно действие — одна функция»): bank-write (выписки, БИК для 1С),
// robot-api/knp.ts (счета из кабинета налогоплательщика приходят без БИК). Нет банка в списке — БИК остаётся пустым, его вводят руками.
export const BANK_KZ: Record<string, { bik: string; name: string }> = {
  '722': { bik: 'CASPKZKA', name: 'АО «Kaspi Bank»' },
  '601': { bik: 'HSBKKZKX', name: 'АО «Народный Банк Казахстана»' },
  '856': { bik: 'KCJBKZKX', name: 'АО «Банк ЦентрКредит»' },
  '965': { bik: 'IRTYKZKA', name: 'АО «ForteBank»' },
  '998': { bik: 'TSESKZKA', name: 'АО «First Heartland Jusan Bank»' },
  '948': { bik: 'EURIKZKA', name: 'АО «Евразийский банк»' },
  '551': { bik: 'KSNVKZKA', name: 'АО «Freedom Bank Kazakhstan»' },
  '821': { bik: 'KINCKZKA', name: 'АО «Bank RBK»' },
  '849': { bik: 'NURSKZKX', name: 'АО «Нурбанк»' },
  '914': { bik: 'BRKEKZKA', name: 'АО «Bereke Bank»' },
  '949': { bik: 'ATYNKZKA', name: 'АО «Altyn Bank»' },
  '886': { bik: 'INLMKZKA', name: 'АО «Home Credit Bank»' },
  '913': { bik: 'BKCHKZKA', name: 'АО ДБ «Банк Китая в Казахстане»' },
  '832': { bik: 'CITIKZKA', name: 'АО «Ситибанк Казахстан»' },
  '432': { bik: 'VTBAKZKZ', name: 'АО ДБ «Банк ВТБ (Казахстан)»' },
  '070': { bik: 'KKMFKZ2A', name: 'РГУ «Комитет казначейства МФ РК»' },
};

// банки, по которым bank-write подставлял БИК до 06.12.2026 (запись в 1С): новые коды (832, 432, 070) там не используются без решения Жанны
export const BANK_KZ_1C = new Set(['722', '601', '856', '965', '998', '948', '551', '821', '849', '914', '949', '886', '913']);

// БИК по ИИК: «KZ12722S000012345678» → «CASPKZKA»; не нашли — ''. only1C — только прежний набор (для записи в 1С)
export const bikByIik = (iik: unknown, only1C = false): string => {
  const s = String(iik ?? '').replace(/\s/g, '').toUpperCase(), code = s.slice(4, 7);
  if (!/^KZ\d{2}[0-9A-Z]{16}$/.test(s) || (only1C && !BANK_KZ_1C.has(code))) return '';
  return BANK_KZ[code]?.bik || '';
};
