-- Счета из кабинета налогоплательщика приходят без БИК (замечание Жанны 06.12.2026, ТОО ROOF Market).
-- С этой выкладки robot-api ставит БИК сам по коду банка в ИИК (5–7-й знаки, справочник supabase/functions/_shared/bank_kz.ts).
-- Здесь — разовое дозаполнение снимков, записанных раньше: БИК пустой → по тому же справочнику (копия списка только для этого исправления).
-- Повторяемо: заполненный БИК не трогает, второй запуск ничего не меняет.
with bk(code, bik) as (values
  ('722', 'CASPKZKA'), ('601', 'HSBKKZKX'), ('856', 'KCJBKZKX'), ('965', 'IRTYKZKA'), ('998', 'TSESKZKA'), ('948', 'EURIKZKA'),
  ('551', 'KSNVKZKA'), ('821', 'KINCKZKA'), ('849', 'NURSKZKX'), ('914', 'BRKEKZKA'), ('949', 'ATYNKZKA'), ('886', 'INLMKZKA'),
  ('913', 'BKCHKZKA'), ('832', 'CITIKZKA'), ('432', 'VTBAKZKZ'), ('070', 'KKMFKZ2A')
), fix as (
  select c.id,
         jsonb_agg(case when coalesce(b ->> 'bik', '') = '' and bk.bik is not null then b || jsonb_build_object('bik', bk.bik) else b end order by n) as banks
  from public.companies c
  cross join lateral jsonb_array_elements(c.kgd_card -> 'banks') with ordinality as t(b, n)
  left join bk on bk.code = substr(upper(replace(b ->> 'iik', ' ', '')), 5, 3)
  where jsonb_typeof(c.kgd_card -> 'banks') = 'array'
    and exists (select 1 from jsonb_array_elements(c.kgd_card -> 'banks') x where coalesce(x ->> 'bik', '') = '')
  group by c.id
)
update public.companies c set kgd_card = jsonb_set(c.kgd_card, '{banks}', fix.banks)
from fix where fix.id = c.id and fix.banks is distinct from c.kgd_card -> 'banks';
