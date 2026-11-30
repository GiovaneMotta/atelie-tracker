-- =====================================================================
-- 0030_sob_encomenda.sql        NÃO APLICADA — para revisão
--
-- Modelo de disponibilidade por STATUS do produto, sem controle por
-- quantidade física (operação sob encomenda / reposição).
--
-- ADITIVA: recria 3 funções com CREATE OR REPLACE. NÃO apaga a tabela
-- inventory, NÃO remove gatilhos, NÃO altera pedidos existentes nem
-- nenhuma linha de estoque. Idempotente (funciona esteja o banco na 0019
-- ou na 0026). O ROLLBACK completo e auto-contido está no fim do arquivo:
-- traz as três funções anteriores INTEIRAS, sem depender de outros arquivos.
--
-- Pré-requisitos (já presentes no banco): função coupon_eval (0018),
-- colunas atuais de orders/order_items, product_variants/product_addons.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) Disponibilidade deixa de depender da quantidade física.
--    public_stock passa a NÃO devolver contagem: o site trata todos os
--    produtos como "sem contagem" e vende sem limite. Mantém a MESMA
--    assinatura (sku, size, disponivel) e as MESMAS permissões. A tabela
--    inventory e a tela Estoque do CRM continuam intactas — a tela lê
--    inventory direto, não esta função.
-- ---------------------------------------------------------------------
create or replace function public.public_stock()
returns table (sku text, size text, disponivel integer)
language sql
stable
security definer
set search_path = public
as $$
  select null::text, null::text, null::integer where false;
$$;
revoke all on function public.public_stock() from public;
grant execute on function public.public_stock() to anon, authenticated;

-- ---------------------------------------------------------------------
-- 2) Reservas e baixas automáticas desligadas.
--    inventory_mover vira no-op: nenhum pedido (do site OU manual do CRM)
--    reserva ou baixa estoque. As contagens atuais ficam CONGELADAS
--    (preservadas). Como nada se move, mudar o status de pedidos antigos
--    não toca no estoque. Mantém a MESMA assinatura — os gatilhos (e a
--    explosão de kits da 0021) seguem chamando, sem efeito. O ajuste
--    manual de estoque (tela Estoque do CRM) NÃO usa esta função (faz
--    UPDATE direto), então continua funcionando normalmente.
-- ---------------------------------------------------------------------
create or replace function public.inventory_mover(
  p_product uuid, p_variant uuid, p_qty integer, p_de text, p_para text
) returns void
language plpgsql
as $$
begin
  return;   -- modelo sob encomenda: não controla quantidade
end;
$$;

-- ---------------------------------------------------------------------
-- 3) create_site_order:
--    (a) pedido do site NASCE RASCUNHO (interesse, não venda nem reserva);
--    (b) só produto com status 'ativo' gera pedido — 'esgotado', 'inativo'
--        e 'oculto' são recusados NO BANCO (não só escondidos na tela);
--    (c) corrige o bug "record v_variant is not assigned yet": a variante
--        passa a ser lida em VARIÁVEIS ESCALARES, não num record.
--    Preserva: snapshot de preço (price_cash + delta da variante), adicionais
--    validados contra product_addons, personalização/bordado, tamanho,
--    cupom (coupon_eval), dedup de cliente, endereço por CEP, UTM no pedido
--    e no cliente, auditoria, idempotência (com a correção da 0026 para
--    pedido cancelado) e SECURITY DEFINER + grants. Frete segue 0 aqui, como
--    em todas as versões anteriores (combinado no WhatsApp / tratado no CRM).
--    Diferença intencional vs 0026: NÃO chama liberar_reservas_expiradas —
--    no modelo sob encomenda não há reserva de 48h a expirar.
-- ---------------------------------------------------------------------
create or replace function public.create_site_order(payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_idem_raw      text := nullif(trim(payload->>'idempotency_key'), '');
  v_idem_key      text;
  v_existing      jsonb;
  v_cust          jsonb := coalesce(payload->'customer', '{}'::jsonb);
  v_name          text := nullif(trim(v_cust->>'name'), '');
  v_phone         text := nullif(regexp_replace(coalesce(v_cust->>'phone',''), '[^0-9]', '', 'g'), '');
  v_email         text := nullif(lower(trim(coalesce(v_cust->>'email',''))), '');
  v_cep           text := nullif(regexp_replace(coalesce(v_cust->>'cep',''), '[^0-9]', '', 'g'), '');
  v_notes         text := nullif(trim(payload->>'notes'), '');
  v_channel       text := coalesce(nullif(trim(payload->>'channel'), ''), 'site');
  v_utm           jsonb := payload->'utm';
  v_items         jsonb := payload->'items';
  v_item          jsonb;
  v_addon         jsonb;
  v_prod          record;
  v_size          text;
  v_variant_id    uuid;              -- escalares (antes: v_variant record -> bug)
  v_variant_size  text;
  v_variant_delta numeric(12,2);
  v_qty           integer;
  v_addon_qty     integer;
  v_unit          numeric(12,2);
  v_addon_price   numeric(12,2);
  v_addon_sum     numeric(12,2);
  v_addons        jsonb;
  v_bordar        text;
  v_line          numeric(12,2);
  v_subtotal      numeric(12,2) := 0;
  v_total         numeric(12,2);
  v_built         jsonb := '[]'::jsonb;
  v_customer_id   uuid;
  v_address_id    uuid;
  v_order         record;
  v_result        jsonb;
  v_coupon_in     text := upper(nullif(trim(payload->>'coupon_code'), ''));
  v_coupon_out    text := null;
  v_discount      numeric(12,2) := 0;
  v_eval          jsonb;
begin
  if v_name is null then
    raise exception 'Informe o nome do cliente.';
  end if;
  if v_items is null or jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) = 0 then
    raise exception 'O pedido não tem itens.';
  end if;
  if v_idem_raw is null then
    raise exception 'Requisição inválida (sem chave de idempotência).';
  end if;

  -- idempotência (mantém a correção da 0026: pedido cancelado libera a chave)
  v_idem_key := 'order:site:' || v_idem_raw;
  insert into public.idempotency_keys(key, scope) values (v_idem_key, 'order')
    on conflict (key) do nothing;
  if not found then
    select result into v_existing from public.idempotency_keys where key = v_idem_key;
    if v_existing ? 'number'
       and exists (select 1 from public.orders
                    where number = (v_existing->>'number')::integer
                      and status = 'cancelado') then
      delete from public.idempotency_keys where key = v_idem_key;
      insert into public.idempotency_keys(key, scope) values (v_idem_key, 'order');
    else
      return coalesce(v_existing, jsonb_build_object('ok', true, 'duplicate', true));
    end if;
  end if;

  for v_item in select * from jsonb_array_elements(v_items) loop
    select id, name, sku, price_cash, status
      into v_prod
      from public.products
     where sku = (v_item->>'sku')
     limit 1;
    if v_prod.id is null then
      raise exception 'Produto não encontrado: %', coalesce(v_item->>'sku','(sem sku)');
    end if;
    -- disponibilidade por STATUS: só 'ativo' vende; esgotado/inativo/oculto não.
    if v_prod.status <> 'ativo' then
      raise exception 'Produto indisponível: %', v_prod.name;
    end if;

    v_qty := greatest(1, floor(coalesce((v_item->>'quantity')::numeric, 1))::int);

    -- variante (tamanho) em ESCALARES — sem record não-atribuído
    v_size := nullif(trim(v_item->>'size'), '');
    v_variant_id := null; v_variant_size := null; v_variant_delta := 0;
    if v_size is not null then
      select id, size, coalesce(price_delta, 0)
        into v_variant_id, v_variant_size, v_variant_delta
        from public.product_variants
       where product_id = v_prod.id and is_active and upper(size) = upper(v_size)
       limit 1;
      if v_variant_id is null then
        raise exception 'Tamanho indisponivel para %: %', v_prod.name, v_size;
      end if;
    end if;

    v_unit := round(coalesce(v_prod.price_cash, 0) + coalesce(v_variant_delta, 0), 2);

    -- adicionais: preço validado contra product_addons (não confia no cliente)
    v_addon_sum := 0;
    v_addons := '[]'::jsonb;
    if jsonb_typeof(v_item->'accessories') = 'array' then
      for v_addon in select * from jsonb_array_elements(v_item->'accessories') loop
        select price into v_addon_price
          from public.product_addons
         where is_active
           and lower(name) = lower(coalesce(v_addon->>'name',''))
           and (product_id = v_prod.id or product_id is null)
         order by product_id nulls last
         limit 1;
        v_addon_price := round(coalesce(v_addon_price, 0), 2);
        v_addon_qty := greatest(1, floor(coalesce((v_addon->>'qty')::numeric, 1))::int);
        v_addon_sum := v_addon_sum + v_addon_price * v_addon_qty;
        v_addons := v_addons || jsonb_build_object(
          'name', coalesce(v_addon->>'name',''), 'price', v_addon_price, 'qty', v_addon_qty);
      end loop;
    end if;

    v_line := round((v_unit + v_addon_sum) * v_qty, 2);
    v_subtotal := v_subtotal + v_line;
    v_bordar := nullif(trim(v_item->>'nome'), '');

    v_built := v_built || jsonb_build_object(
      'product_id',   v_prod.id,
      'variant_id',   v_variant_id,
      'name',         v_prod.name
                       || case when v_variant_id is not null then ' — ' || v_variant_size else '' end
                       || case when v_bordar is not null then ' — bordar: ' || v_bordar else '' end,
      'sku',          v_prod.sku,
      'quantity',     v_qty,
      'unit_price',   v_unit,
      'addons',       v_addons,
      'customization',case when v_bordar is not null then jsonb_build_object('nome', v_bordar) else '{}'::jsonb end,
      'line_total',   v_line
    );
  end loop;

  v_subtotal := round(v_subtotal, 2);

  -- cupom (opcional): desconto recalculado no servidor, conta o uso
  if v_coupon_in is not null then
    v_eval := public.coupon_eval(v_coupon_in, v_subtotal);
    if (v_eval->>'valid')::boolean then
      v_discount   := round(coalesce((v_eval->>'discount')::numeric, 0), 2);
      v_coupon_out := v_eval->>'code';
      update public.coupons set uses_count = uses_count + 1, updated_at = now()
       where upper(code) = v_coupon_out;
    end if;
  end if;

  v_total := round(greatest(v_subtotal - v_discount, 0), 2);

  -- cliente: dedup por telefone, senão e-mail; senão cria (com UTM)
  if v_phone is not null then
    select id into v_customer_id from public.customers
     where phone = v_phone or whatsapp = v_phone limit 1;
  end if;
  if v_customer_id is null and v_email is not null then
    select id into v_customer_id from public.customers where email = v_email limit 1;
  end if;
  if v_customer_id is null then
    insert into public.customers(name, phone, whatsapp, email, origin, utm, first_contact_at, last_interaction_at)
    values (v_name, v_phone, v_phone, v_email, 'catalogo', v_utm, now(), now())
    returning id into v_customer_id;
  else
    update public.customers
       set last_interaction_at = now(),
           email = coalesce(email, v_email),
           utm   = coalesce(utm, v_utm)
     where id = v_customer_id;
  end if;

  -- endereço (se veio CEP): reaproveita se já existir
  if v_cep is not null then
    select id into v_address_id from public.customer_addresses
     where customer_id = v_customer_id
       and regexp_replace(coalesce(cep,''),'[^0-9]','','g') = v_cep
     limit 1;
    if v_address_id is null then
      insert into public.customer_addresses(customer_id, label, cep, is_default)
      values (v_customer_id, 'Site', v_cep, true)
      returning id into v_address_id;
    end if;
  end if;

  -- RASCUNHO: interesse registrado, estoque intocado. Frete = 0 aqui.
  insert into public.orders(
    customer_id, address_id, subtotal, discount, shipping_cost, total,
    payment_status, status, channel, notes, utm, coupon_code
  ) values (
    v_customer_id, v_address_id, v_subtotal, v_discount, 0, v_total,
    'pendente', 'rascunho', v_channel, v_notes, v_utm, v_coupon_out
  ) returning * into v_order;

  insert into public.order_items(
    order_id, product_id, variant_id, name, sku, quantity, unit_price, addons, customization, line_total)
  select v_order.id,
         (e->>'product_id')::uuid, nullif(e->>'variant_id','')::uuid, e->>'name', e->>'sku',
         (e->>'quantity')::int, (e->>'unit_price')::numeric,
         e->'addons', e->'customization', (e->>'line_total')::numeric
    from jsonb_array_elements(v_built) e;

  insert into public.audit_logs(actor_id, action, entity, entity_id, new_value, reason)
  values (null, 'create', 'order', v_order.id::text,
          jsonb_build_object('number', v_order.number, 'total', v_total, 'discount', v_discount,
                             'coupon', v_coupon_out, 'channel', v_channel, 'source', 'site'),
          'Pedido criado pelo site');

  v_result := jsonb_build_object(
    'ok', true, 'order_id', v_order.id, 'number', v_order.number,
    'subtotal', v_subtotal, 'discount', v_discount, 'coupon', v_coupon_out, 'total', v_total);
  update public.idempotency_keys set result = v_result where key = v_idem_key;

  return v_result;
end;
$$;
revoke all on function public.create_site_order(jsonb) from public;
grant execute on function public.create_site_order(jsonb) to anon, authenticated;


-- =====================================================================
-- ROLLBACK — AUTO-CONTIDO
-- Reativa o controle de estoque por quantidade. Para reverter, rode o
-- bloco desejado (descomente). As três funções abaixo são as definições
-- anteriores, reproduzidas na íntegra — não é preciso abrir outros arquivos.
--
-- Observação: a create_site_order anterior (0026) trazia o bug do v_variant
-- (acessório sem tamanho). Se quiser apenas reativar o controle de estoque
-- MANTENDO a correção, rode só R1 e R2 e NÃO rode R3.
-- ---------------------------------------------------------------------
--
-- R1) public_stock — versão da 0021 (contagem por peça e por kit):
-- create or replace function public.public_stock()
-- returns table (sku text, size text, disponivel integer)
-- language sql stable security definer set search_path = public
-- as $$
--   with controlado as (
--     select i.variant_id, v.product_id, v.size,
--            greatest(i.quantity - i.reserved, 0)::integer as disp
--       from public.inventory i
--       join public.product_variants v on v.id = i.variant_id
--      where i.variant_id is not null
--     union all
--     select null::uuid, i.product_id, null::text,
--            greatest(i.quantity - i.reserved, 0)::integer
--       from public.inventory i
--      where i.variant_id is null and i.product_id is not null
--   ),
--   alvos as (
--     select p.id as product_id, p.sku, v.id as variant_id, v.size
--       from public.products p
--       left join public.product_variants v on v.product_id = p.id and v.is_active
--      where p.status not in ('inativo', 'oculto') and p.sku is not null
--   )
--   select a.sku, a.size,
--          min(case when d.disp is null then 999999
--                   else floor(d.disp::numeric / greatest(k.qtd, 1))::integer end)::integer
--     from alvos a
--     cross join lateral public.inventory_consumo(a.product_id, a.variant_id, 1, '[]'::jsonb) k
--     left join lateral (
--       select c.disp from controlado c
--        where (k.variacao is not null and c.variant_id = k.variacao)
--           or (c.variant_id is null and c.product_id = k.produto)
--        order by (c.variant_id is null) limit 1
--     ) d on true
--    group by a.sku, a.size
--   having min(case when d.disp is null then 999999
--                   else floor(d.disp::numeric / greatest(k.qtd, 1))::integer end) < 999999;
-- $$;
-- revoke all on function public.public_stock() from public;
-- grant execute on function public.public_stock() to anon, authenticated;
--
-- R2) inventory_mover — versão da 0026 (trava a linha, relê, decide):
-- create or replace function public.inventory_mover(
--   p_product uuid, p_variant uuid, p_qty integer, p_de text, p_para text
-- ) returns void language plpgsql security definer set search_path = public as $$
-- declare
--   v_qtd integer := greatest(coalesce(p_qty, 0), 0);
--   d_res integer; d_qtd integer; v_linha record;
--   v_nova_res integer; v_nova_qtd integer;
-- begin
--   if v_qtd = 0 or p_de = p_para then return; end if;
--   d_res := (inventory_peso_reserva(p_para) - inventory_peso_reserva(p_de)) * v_qtd;
--   d_qtd := (inventory_peso_baixa(p_de) - inventory_peso_baixa(p_para)) * v_qtd;
--   if d_res = 0 and d_qtd = 0 then return; end if;
--   if p_variant is not null then
--     select * into v_linha from public.inventory where variant_id = p_variant for update;
--   end if;
--   if v_linha.id is null and p_product is not null then
--     select * into v_linha from public.inventory where product_id = p_product and variant_id is null for update;
--   end if;
--   if v_linha.id is null then return; end if;
--   v_nova_res := greatest(v_linha.reserved + d_res, 0);
--   v_nova_qtd := v_linha.quantity + d_qtd;
--   if v_nova_qtd < 0 or v_nova_res > v_nova_qtd then
--     raise exception 'SEM_ESTOQUE' using errcode = 'check_violation',
--       detail = format('disponivel %s, pedido %s', v_linha.quantity - v_linha.reserved, v_qtd),
--       hint = 'Esta peca acabou ou esta reservada em outro pedido.';
--   end if;
--   update public.inventory set reserved = v_nova_res, quantity = v_nova_qtd, updated_at = now()
--    where id = v_linha.id;
-- end;
-- $$;
--
-- R3) create_site_order — NÃO precisa reverter.
--     A versão desta migration (0030) corrige o v_variant e já é compatível
--     com o controle de estoque restaurado por R1+R2: o pedido do site nasce
--     'rascunho' (fase 'nenhum', não reserva) e, ao ser movido para
--     'aguardando_pagamento' no atendimento, o inventory_mover restaurado (R2)
--     volta a reservar normalmente. Portanto, o ROLLBACK COMPLETO é R1 + R2.
--     (Se mesmo assim quiser a create_site_order idêntica à 0026 — que
--     reintroduz o bug do v_variant —, a definição está em
--     0026_estoque_seguro.sql, seção 5.)
-- =====================================================================
