-- ТОЛЬКО ДЛЯ esep-test (демо-данные): ИП «Демо Маркет» на СНР получает дополнительный ОКЭД 69202 — как у ИП БС ЕСЕП —
-- для проверки «Контроля порога СНР» по перечню ПП РК № 970 (вид деятельности № 23). В боевую базу не применять.
update public.companies c
   set requisites = jsonb_set(coalesce(c.requisites, '{}'::jsonb), '{oked}',
         coalesce(case when jsonb_typeof(c.requisites -> 'oked') = 'array' then c.requisites -> 'oked' end, '[]'::jsonb)
         || jsonb_build_array(jsonb_build_array('69202', coalesce((select o.name from public.oked o where o.code = '69202'), ''))))
 where c.name ilike '%Демо Маркет%' and c.tax_regime = 'simplified'
   and not coalesce(c.requisites -> 'oked', '[]'::jsonb) @> '[["69202"]]'::jsonb;
