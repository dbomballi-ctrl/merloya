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
  v_payment_id uuid;
  v_proof_id uuid;
  v_assignment_id uuid;
  v_real_order_id uuid;
  v_real_merchant_order_id uuid := gen_random_uuid();
  v_attempts integer;
  v_claimed integer;
  v_cancel_actor uuid := gen_random_uuid();
  v_cancel_order uuid;
  v_cancel_suborder uuid := gen_random_uuid();
  v_cancel_result jsonb;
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

  -- A real delivery order queues recipient-specific WhatsApp lifecycle events.
  v_order := jsonb_set(v_order, '{status}', '"awaiting_transfers"'::jsonb);
  v_order := jsonb_set(v_order, '{is_demo}', 'false'::jsonb);
  v_order := jsonb_set(v_order, '{fulfillment_type}', '"delivery"'::jsonb);
  v_order := jsonb_set(v_order, '{delivery_address}', '"Av. Prueba 123"'::jsonb);
  v_order := jsonb_set(v_order, '{delivery_latitude}', ' -34.6000'::jsonb);
  v_order := jsonb_set(v_order, '{delivery_longitude}', ' -58.4000'::jsonb);
  v_order := jsonb_set(v_order, '{shipping_total}', '100'::jsonb);
  v_order := jsonb_set(v_order, '{total_amount}', to_jsonb(v_price + 100));
  v_real_order_id := (public.create_merlo_transfer_order(
    gen_random_uuid(), repeat('c',64), v_order,
    jsonb_build_array(jsonb_build_object(
      'id',v_real_merchant_order_id,'merchant_id',v_merchant_id,
      'subtotal',v_price,'route_distance_km',1,'shipping_fee',100,
      'delivery_rate_tier_id',null,'delivery_address_snapshot','Av. Prueba 123',
      'merchant_name_snapshot','Comercio demo'
    )),
    jsonb_build_array(jsonb_build_object(
      'merchant_order_id',v_real_merchant_order_id,'product_id',v_product_id,
      'product_name_snapshot',v_product_name,'unit_price',v_price,'quantity',1
    )),
    '[]'::jsonb
  )->>'order_id')::uuid;

  select count(*) into v_count from public.whatsapp_event_outbox where order_id = v_real_order_id;
  if v_count <> 0 then raise exception 'Order creation queued an unsupported WhatsApp event'; end if;

  insert into public.transfer_payments(order_id,merchant_order_id,payee_type,merchant_id,amount,destination_snapshot)
  values (v_real_order_id,v_real_merchant_order_id,'merchant',v_merchant_id,1,'{"alias":"demo"}'::jsonb)
  returning id into v_payment_id;

  insert into public.payment_proofs(payment_id,storage_path,uploaded_by,operation_number)
  values (v_payment_id,v_merchant_id::text||'/'||v_payment_id::text||'/proof.pdf',v_merchant_id,'CI-OP-123')
  returning id into v_proof_id;

  select count(*) into v_count from public.whatsapp_event_outbox
  where order_id=v_real_order_id and event_type='payment_proof_submitted'
    and payload->>'recipient_type' in ('customer','merchant');
  if v_count <> 2 then raise exception 'Payment proof did not queue customer and merchant notifications'; end if;

  select count(*) into v_count from public.payment_proofs
  where id=v_proof_id and operation_number='CI-OP-123';
  if v_count <> 1 then raise exception 'Payment operation number was not persisted'; end if;

  update public.merchant_orders set status='confirmed' where id=v_real_merchant_order_id;
  update public.merchant_orders set status='preparing' where id=v_real_merchant_order_id;
  update public.merchant_orders set status='dispatched' where id=v_real_merchant_order_id;
  select count(*) into v_count from public.whatsapp_event_outbox
  where order_id=v_real_order_id and event_type='all_merchants_ready'
    and payload->>'recipient_type'='admin';
  if v_count <> 1 then raise exception 'Ready merchant event was not queued for admin'; end if;

  insert into public.delivery_assignments(order_id,courier_id,assigned_by,status)
  values (v_real_order_id,v_merchant_id,v_merchant_id,'assigned')
  returning id into v_assignment_id;
  select count(*) into v_count from public.whatsapp_event_outbox
  where order_id=v_real_order_id and event_type='courier_assigned'
    and payload->>'recipient_type'='courier';
  if v_count <> 1 then raise exception 'Courier assignment event was not queued'; end if;

  update public.delivery_assignments set status='picked_up' where id=v_assignment_id;
  select count(*) into v_count from public.whatsapp_event_outbox
  where order_id=v_real_order_id and event_type='delivery_picked_up'
    and payload->>'recipient_type'='customer';
  if v_count <> 1 then raise exception 'Pickup event was not queued for customer'; end if;

  update public.delivery_assignments set status='delivered' where id=v_assignment_id;
  select count(*) into v_count from public.whatsapp_event_outbox
  where order_id=v_real_order_id and event_type='delivery_delivered'
    and payload->>'recipient_type'='customer';
  if v_count <> 1 then raise exception 'Delivery event was not queued for customer'; end if;
  select count(*) into v_count from public.whatsapp_event_outbox
  where order_id=v_real_order_id and event_type='delivery_delivered'
    and payload->>'recipient_type'='merchant';
  if v_count <> 1 then raise exception 'Delivery event was not queued for merchant'; end if;

  select count(*) into v_count from public.whatsapp_event_outbox where order_id=v_real_order_id;
  if v_count <> 7 then raise exception 'Unexpected number of WhatsApp lifecycle events: %', v_count; end if;

  -- Exercise atomic claiming and recovery of a worker that abandoned its lease.
  select id into v_event_id from public.whatsapp_event_outbox
  where order_id=v_real_order_id order by created_at limit 1;
  update public.whatsapp_event_outbox set status='sent'
  where order_id=v_real_order_id and id<>v_event_id;

  select count(*) into v_claimed
  from public.claim_whatsapp_outbox_batch(1) where id=v_event_id;
  if v_claimed <> 1 then raise exception 'Outbox event was not claimed'; end if;

  update public.whatsapp_event_outbox
  set claimed_at = now() - interval '11 minutes'
  where id = v_event_id;

  select count(*) into v_claimed
  from public.claim_whatsapp_outbox_batch(1) where id=v_event_id;
  select attempts into v_attempts from public.whatsapp_event_outbox where id=v_event_id;
  if v_claimed <> 1 or v_attempts <> 2 then
    raise exception 'Abandoned WhatsApp claim was not recovered';
  end if;

  -- A cancellation keeps snapshots while preventing a new transfer proof.
  insert into auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
  values(v_cancel_actor,'authenticated','authenticated','cancel-'||v_cancel_actor||'@merloya.test','',now(),'{}','{"nombre":"Admin CI"}',now(),now());
  update public.profiles set role='admin' where id=v_cancel_actor;
  v_cancel_order := (public.create_merlo_transfer_order(
    gen_random_uuid(), repeat('d',64), v_order,
    jsonb_build_array(jsonb_build_object(
      'id',v_cancel_suborder,'merchant_id',v_merchant_id,
      'subtotal',v_price,'route_distance_km',1,'shipping_fee',100,
      'delivery_rate_tier_id',null,'delivery_address_snapshot','Av. Prueba 123',
      'merchant_name_snapshot','Comercio demo'
    )),
    jsonb_build_array(jsonb_build_object(
      'merchant_order_id',v_cancel_suborder,'product_id',v_product_id,
      'product_name_snapshot',v_product_name,'unit_price',v_price,'quantity',1
    )),
    jsonb_build_array(jsonb_build_object(
      'merchant_order_id',v_cancel_suborder,'merchant_id',v_merchant_id,
      'payee_type','merchant','amount',v_price+100,'destination_snapshot','{"alias":"prueba"}'::jsonb
    ))
  )->>'order_id')::uuid;

  begin
    perform public.cancel_merlo_unpaid_order(v_cancel_order,v_merchant_id);
    raise exception 'Merchant was able to cancel the whole unpaid order';
  exception when insufficient_privilege then null;
  end;

  v_cancel_result:=public.cancel_merlo_unpaid_order(v_cancel_order,v_cancel_actor);
  if v_cancel_result->>'status' is distinct from 'cancelled'
     or public.cancel_merlo_unpaid_order(v_cancel_order,v_cancel_actor)<>v_cancel_result
     or (select status from public.orders where id=v_cancel_order) is distinct from 'cancelled'
     or (select status from public.merchant_orders where id=v_cancel_suborder) is distinct from 'cancelled'
     or (select status from public.transfer_payments where order_id=v_cancel_order) is distinct from 'cancelled'
     or not exists (select 1 from public.order_items where merchant_order_id=v_cancel_suborder) then
    raise exception 'Cancellation duplicated, lost history, or left active records';
  end if;

  begin
    perform public.cancel_merlo_unpaid_order(v_real_order_id,v_cancel_actor);
    raise exception 'Order with a proof was incorrectly cancelled';
  exception when invalid_parameter_value then null;
  end;

  raise notice 'PASS transactional checkout, idempotency, demo isolation, WhatsApp lifecycle events, outbox lease recovery and unpaid cancellation';
end;
$checkout_test$;

rollback;
