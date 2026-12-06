// Проверка разбора КСЭ из кабинета статистики → сектор для КБе (rqKseCode в cabinet/index.html): все 9 подписей RQ_KBE_SECTOR,
// с кодом и без, капсом; запуск: node ops/cabinet/kbe_kse_test.mjs (из корня репозитория)
import fs from 'fs';
const s = fs.readFileSync(new URL('../../cabinet/index.html', import.meta.url), 'utf8');
const sec = s.match(/const RQ_KBE_SECTOR = (\{[\s\S]*?\});/)[1];
const fn = s.match(/const rqKseCode = (\(raw\) => \{[\s\S]*?return w \? w\[1\] : ''; \});/)[1];
const RQ = eval('(' + sec + ')'), code = eval(fn);
let bad = 0; const chk = (x, want) => { const g = code(x); if (g !== want) { bad++; console.log('FAIL', JSON.stringify(x), 'got', g, 'want', want); } };
for (const [n, t] of Object.entries(RQ)) { chk(t, n); chk(n, n); chk(n + ' - ' + t, n); chk(n + ' ' + t, n); chk(t.toUpperCase(), n); }
chk('Негосударственные нефинансовые организации', '7'); chk('Государственные нефинансовые организации', '6'); chk('Центральный банк', '3'); chk('Национальный банк Республики Казахстан', '3');
chk('Некоммерческие организации, обслуживающие домашние хозяйства', '8'); chk('Домашние хозяйства', '9'); chk('Другие депозитные организации', '4'); chk('Банки второго уровня', '4');
chk('Другие финансовые организации', '5'); chk('Местные органы управления', '2'); chk('Правительство', '1'); chk('', ''); chk('непонятно', ''); chk('17', '7'); chk('19', '9'); chk('Центральные госорганы', '1');
console.log(bad ? bad + ' FAIL' : 'ALL OK (' + Object.keys(RQ).length + ' секторов × 5 + 16)'); if (bad) process.exit(1);
