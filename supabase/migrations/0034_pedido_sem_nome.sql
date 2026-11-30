-- =====================================================================
-- 0034_pedido_sem_nome.sql
--
-- O nome do cliente deixa de ser obrigatório no pedido do site.
--
-- A gaveta do carrinho travava o botão "Enviar pedido no WhatsApp" com o
-- nome em branco, e o banco travava junto (raise exception). Só que quem
-- fecha pelo WhatsApp já chega identificada pela própria conversa: o nome
-- antes do clique era uma porteira a menos de pedido, não um dado que
-- faltasse. Telefone e CEP já eram opcionais dos dois lados.
--
-- O que muda, e só isto:
--   1. Sai o "if v_name is null then raise exception".
--   2. customers.name é NOT NULL no schema (0002), então o pedido sem nome
--      cria o cliente como 'Cliente do site'.
--   3. Se essa mesma pessoa voltar e disser o nome, ele substitui o
--      marcador. Nome já preenchido no painel nunca é sobrescrito.
--
-- O resto da função é IDÊNTICO ao da 0030 (este arquivo foi gerado a
-- partir dela): snapshot de preço, adicionais validados contra
-- product_addons, bordado, tamanho, cupom, dedup de cliente, endereço por
-- CEP, UTM, auditoria, idempotência e SECURITY DEFINER + grants.
--
-- EFEITO COLATERAL A SABER: pedido sem nome E sem telefone não tem como ser
-- deduplicado — cada um cria um 'Cliente do site' novo no painel. Com o
-- telefone preenchido o dedup continua funcionando normalmente.
--
-- Aditiva e idempotente. Rollback: reaplicar a 0030.
-- =====================================================================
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
  /* O nome deixou de barrar o pedido (0034). Quem fecha pelo WhatsApp já
     chega identificada pela conversa; exigir o nome antes disso só custava
     pedidos. Sem nome, o cliente entra como 'Cliente do site' — a coluna
     customers.name é not null — e a Lili completa no painel. */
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
    values (coalesce(v_name, 'Cliente do site'), v_phone, v_phone, v_email, 'catalogo', v_utm, now(), now())
    returning id into v_customer_id;
  else
    update public.customers
       set last_interaction_at = now(),
           email = coalesce(email, v_email),
           utm   = coalesce(utm, v_utm),
           /* comprou sem se identificar antes e agora disse o nome: assume.
              Nome já preenchido no painel NÃO é sobrescrito. */
           name  = case when v_name is not null and name = 'Cliente do site'
                        then v_name else name end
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
