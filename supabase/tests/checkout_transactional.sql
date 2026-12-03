-- Transactional checkout and WhatsApp outbox behavior tests.
-- All fixture writes are rolled back; no order or notification is persisted.
begin;

do $checkout_test$
declare
  v_merchant_id uuid;
  v_product_id uuid;
  v_product_name text;
  v_price numeric;
  v_order_id uuid;
  v_merchant_order_id uuid := gen_random_uuid();
  v_idempotency_key uuid := gen_random_uuid();
  v_fingerprint text := repeat('a', 64);
  v_order jsonb;
  v_merchant_orders jsonb;
  v_order_items jsonb;
  v_first jsonb;
  v_second jsonb;
  v_count integer;
  v_event_id uuid;
  v_real_order_id uuid;
  v_real_merchant_order_id uuid := gen_random_uuid();
  v_attempts integer;
  v_claimed integer;
begin
  select id into v_merchant_id
  from public.profiles
  where role = 'comercio' and is_demo = true
  order by created_at
  limit 1;

  if v_merchant_id is null then
    raise exception 'Demo merchant fixture is missing';
  end if;

  select id, nombre, precio into v_product_id, v_product_name, v_price
  from public.products
  where comercio_id = v_merchant_id and is_demo = true
  order by created_at
  limit 1;

  if v_product_id is null then
    raise exception 'Demo product fixture is missing';
  end if;

  v_order := jsonb_build_object(
    'customer_id', v_merchant_id,
    'fulfillment_type', 'pickup',
    'delivery_address', 'Retiro en comercio',
    'subtotal', v_price,
    'shipping_total', 0,
    'total_amount', v_price,
    'status', 'confirmed',
    'is_demo', true
  );
  v_merchant_orders := jsonb_build_array(jsonb_build_object(
    'id', v_merchant_order_id,
    'merchant_id', v_merchant_id,
    'subtotal', v_price,
    'route_distance_km', 0,
    'shipping_fee', 0,
    'delivery_rate_tier_id', null,
    'delivery_address_snapshot', 'Dirección demo',
    'merchant_name_snapshot', 'Comercio demo'
  ));
  v_order_items := jsonb_build_array(jsonb_build_object(
    'merchant_order_id', v_merchant_order_id,
    'product_id', v_product_id,
    'product_name_snapshot', v_product_name,
    'unit_price', v_price,
    'quantity', 1
  ));

  v_first := public.create_merlo_transfer_order(
    v_idempotency_key, v_fingerprint, v_order, v_merchant_orders, v_order_items, '[]'::jsonb
  );
  v_order_id := (v_first->>'order_id')::uuid;
  if v_first->>'replayed' <> 'false' then
    raise exception 'First checkout call was unexpectedly replayed';
  end if;

  v_second := public.create_merlo_transfer_order(
    v_idempotency_key, v_fingerprint, v_order, v_merchant_orders, v_order_items, '[]'::jsonb
  );
  if (v_second->>'order_id')::uuid <> v_order_id or v_second->>'replayed' <> 'true' then
    raise exception 'Idempotent retry did not return the original order';
  end if;

  begin
    perform public.create_merlo_transfer_order(
      v_idempotency_key, repeat('b',64), v_order, v_merchant_orders, v_order_items, '[]'::jsonb
    );
    raise exception 'Reusing an idempotency key with a different fingerprint was accepted';
  exception when sqlstate '22023' then
    null;
  end;

  update public.merchant_orders
  set status = 'confirmed'
  where order_id = v_order_id and status = 'awaiting_transfers';

  select count(*) into v_count from public.orders where id = v_order_id;
  if v_count <> 1 then raise exception 'Checkout did not create exactly one order'; end if;
  select count(*) into v_count from public.merchant_orders where order_id = v_order_id;
  if v_count <> 1 then raise exception 'Checkout did not create exactly one merchant suborder'; end if;
  select count(*) into v_count from public.order_items where merchant_order_id = v_merchant_order_id;
  if v_count <> 1 then raise exception 'Checkout did not create exactly one order item'; end if;
  select count(*) into v_count from public.transfer_payments where order_id = v_order_id;
  if v_count <> 0 then raise exception 'Demo checkout created real transfer obligations'; end if;
  select count(*) into v_count from public.whatsapp_event_outbox where order_id = v_order_id;
  if v_count <> 0 then raise exception 'Demo checkout enqueued a WhatsApp notification'; end if;

  -- A non-demo order must enqueue exactly one WhatsApp event.
  v_order := jsonb_set(v_order, '{status}', '"awaiting_transfers"'::jsonb);
  v_order := jsonb_set(v_order, '{is_demo}', 'false'::jsonb);
  v_real_order_id := (public.create_merlo_transfer_order(
    gen_random_uuid(), repeat('c',64), v_order,
    jsonb_build_array(jsonb_build_object(
      'id',v_real_merchant_order_id,'merchant_id',v_merchant_id,
      'subtotal',v_price,'route_distance_km',0,'shipping_fee',0,
      'delivery_rate_tier_id',null,'delivery_address_snapshot','Dirección demo',
      'merchant_name_snapshot','Comercio demo'
    )),
    jsonb_build_array(jsonb_build_object(
      'merchant_order_id',v_real_merchant_order_id,'product_id',v_product_id,
      'product_name_snapshot',v_product_name,'unit_price',v_price,'quantity',1
    )),
    '[]'::jsonb
  )->>'order_id')::uuid;

  select count(*) into v_count from public.whatsapp_event_outbox where order_id = v_real_order_id;
  if v_count <> 1 then raise exception 'A real order did not enqueue exactly one WhatsApp event'; end if;

  -- Exercise atomic claiming and recovery of a worker that abandoned its lease.
  select id into v_event_id
  from public.whatsapp_event_outbox
  where order_id = v_real_order_id and event_type = 'order_created';

  select count(*) into v_claimed
  from public.claim_whatsapp_outbox_batch(1)
  where id = v_event_id;
  if v_claimed <> 1 then raise exception 'Outbox event was not claimed'; end if;

  update public.whatsapp_event_outbox
  set claimed_at = now() - interval '11 minutes'
  where id = v_event_id;

  select count(*) into v_claimed
  from public.claim_whatsapp_outbox_batch(1)
  where id = v_event_id;
  select attempts into v_attempts from public.whatsapp_event_outbox where id = v_event_id;
  if v_claimed <> 1 or v_attempts <> 2 then
    raise exception 'Abandoned WhatsApp claim was not recovered';
  end if;

  raise notice 'PASS transactional checkout, idempotency, demo isolation and outbox lease recovery';
end;
$checkout_test$;

rollback;
