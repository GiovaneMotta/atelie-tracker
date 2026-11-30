-- =====================================================================
-- 0033_catalog_created_at.sql
--
-- Quarto campo do cadastro que não chegava ao site: created_at.
--
-- O catálogo passou a ter ordenação ("Em destaque", "Menor preço",
-- "Maior preço") e faltava a mais natural de todas numa loja de peças
-- novas: "Mais recentes". O dado sempre existiu — products.created_at,
-- desde a 0002 — mas a public_catalog() não devolvia a coluna, então o
-- site não tinha como saber qual peça é nova.
--
-- Agora vai junto. O site (js/catalog-data.js) lê a data e só oferece a
-- opção "Mais recentes" no seletor quando ela vem preenchida: nenhuma
-- publicação é necessária, a opção aparece sozinha depois desta
-- migration — e desaparece se a RPC voltar atrás.
--
-- Nota sobre o acervo antigo: as peças que entraram pelos seeds em lote
-- compartilham quase o mesmo created_at. Entre elas, "Mais recentes"
-- cai no desempate, que é a curadoria (sort_order). A ordenação fica
-- realmente útil para as peças cadastradas de agora em diante.
--
-- Aditiva: só ACRESCENTA um campo ao JSON. Quem consome os outros não
-- percebe diferença. As permissões da função são preservadas pelo
-- create or replace (não há grant/revoke a refazer).
--
-- Igual à 0024 no resto. Rollback: reaplicar a 0024.
-- =====================================================================
create or replace function public.public_catalog()
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.sort_order nulls last, x.sku), '[]'::jsonb)
  from (
    select p.sku,
           p.name,
           p.description,
           p.price_cash,
           p.price_card,
           p.installments_max,    -- parcelas desta peça
           p.original_price,
           p.status,
           p.images,
           p.featured,
           p.sort_order,
           p.weight_kg,
           p.created_at,          -- data de cadastro (ordenação "Mais recentes")
           coalesce((select array_agg(c.category)
                       from public.product_categories c
                      where c.product_id = p.id), '{}') as categories,
           coalesce((select array_agg(distinct v.size)
                       from public.product_variants v
                      where v.product_id = p.id
                        and v.size is not null
                        and v.is_active), '{}') as sizes,
           coalesce((select jsonb_agg(jsonb_build_object('name', a.name, 'price', a.price))
                       from public.product_addons a
                      where a.product_id = p.id
                        and a.is_active), '[]'::jsonb) as accessories
      from public.products p
     where p.status in ('ativo', 'esgotado')
  ) x;
$function$;
