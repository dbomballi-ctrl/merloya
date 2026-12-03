-- Structural/security smoke tests for the Merlo Ya 2.0 schema and transactional backend.
do $assert$
declare
  v_constraint text;
  v_options text[];
begin
  if to_regclass('public.orders') is null
     or to_regclass('public.merchant_orders') is null
     or to_regclass('public.transfer_payments') is null
     or to_regclass('public.delivery_assignments') is null
     or to_regclass('public.checkout_idempotency') is null then
    raise exception 'Missing expected Merlo Ya 2.0 tables';
  end if;

  if to_regclass('public.public_merchants') is null then
    raise exception 'Missing public_merchants view';
  end if;
  if to_regclass('public.orders_public_code_uidx') is null
     or not exists (
       select 1 from information_schema.columns
       where table_schema='public' and table_name='orders' and column_name='public_code'
     ) then
    raise exception 'Customer tracking public order codes are missing';
  end if;
  if to_regclass('public.orders_customer_created_idx') is null
     or to_regclass('public.merchant_orders_merchant_created_idx') is null
     or to_regclass('public.transfer_payments_order_idx') is null
     or to_regclass('public.payment_proofs_payment_id_idx') is null
     or to_regclass('public.whatsapp_event_outbox_pending_idx') is null
     or to_regclass('public.whatsapp_outbox_processing_lease_idx') is null then
    raise exception 'Missing transactional or WhatsApp outbox performance indexes';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='orders'
      and column_name='fulfillment_type'
  ) then
    raise exception 'orders.fulfillment_type is missing';
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.orders'::regclass
      and conname='orders_fulfillment_type_check'
      and position('pickup' in pg_get_constraintdef(oid)) > 0
  ) then
    raise exception 'orders does not allow pickup fulfillment';
  end if;
  select reloptions into v_options from pg_class where oid='public.public_merchants'::regclass;
  if not coalesce(v_options @> array['security_invoker=true'], false) then
    raise exception 'public_merchants must use security_invoker=true';
  end if;

  select pg_get_constraintdef(oid) into v_constraint
  from pg_constraint
  where conrelid='public.profiles'::regclass and conname='profiles_role_check';
  if v_constraint is null or position('repartidor' in v_constraint)=0 then
    raise exception 'profiles_role_check does not include repartidor';
  end if;

  if not (select relrowsecurity from pg_class where oid='public.checkout_idempotency'::regclass) then
    raise exception 'checkout_idempotency RLS is not enabled';
  end if;
  if (select column_default from information_schema.columns
      where table_schema='public' and table_name='merchant_orders' and column_name='status')
      not like '%awaiting_transfers%' then
    raise exception 'merchant_orders status default is not aligned with its status constraint';
  end if;

  if has_table_privilege('anon','public.profiles','SELECT') then
    raise exception 'anon unexpectedly has table-wide SELECT on profiles';
  end if;
  if not has_column_privilege('anon','public.profiles','domicilio','SELECT') then
    raise exception 'anon cannot read approved merchant pickup address';
  end if;
  if position('domicilio' in pg_get_viewdef('public.public_merchants'::regclass,true)) = 0 then
    raise exception 'public_merchants does not expose approved merchant pickup address';
  end if;
  if has_column_privilege('anon','public.profiles','nombre','SELECT') is not true then
    raise exception 'anon cannot read public merchant name';
  end if;
  if has_table_privilege('authenticated','public.sales','INSERT')
     or has_table_privilege('anon','public.sales','SELECT') then
    raise exception 'legacy sales grants are too broad';
  end if;

  if has_table_privilege('anon','public.orders','SELECT')
     or has_table_privilege('anon','public.merchant_orders','SELECT')
     or has_table_privilege('anon','public.transfer_payments','SELECT')
     or has_table_privilege('anon','public.payment_proofs','SELECT')
     or has_table_privilege('anon','public.merchant_payment_accounts','SELECT')
     or has_table_privilege('anon','public.delivery_assignments','SELECT') then
    raise exception 'anon unexpectedly has access to private commerce tables';
  end if;

  if has_function_privilege('authenticated',
       'public.create_merlo_transfer_order(uuid,text,jsonb,jsonb,jsonb,jsonb)','EXECUTE') then
    raise exception 'authenticated can execute privileged checkout RPC';
  end if;
  if not has_function_privilege('service_role',
       'public.create_merlo_transfer_order(uuid,text,jsonb,jsonb,jsonb,jsonb)','EXECUTE') then
    raise exception 'service_role cannot execute checkout RPC';
  end if;

  if to_regprocedure('public.register_merlo_payment_proof(uuid,text,uuid,text)') is null
     or not exists (
       select 1 from information_schema.columns
       where table_schema='public' and table_name='payment_proofs' and column_name='operation_number'
     ) then
    raise exception 'Payment proof operation number is not stored by the database';
  end if;
  if has_function_privilege('anon','public.register_merlo_payment_proof(uuid,text,uuid,text)','EXECUTE')
     or has_function_privilege('authenticated','public.register_merlo_payment_proof(uuid,text,uuid,text)','EXECUTE')
     or has_function_privilege('anon','public.review_merlo_transfer_payment(uuid,text,text,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.review_merlo_transfer_payment(uuid,text,text,uuid)','EXECUTE')
     or has_function_privilege('anon','public.assign_merlo_delivery_atomic(uuid,uuid,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.assign_merlo_delivery_atomic(uuid,uuid,uuid)','EXECUTE') then
    raise exception 'Untrusted roles can execute privileged payment or delivery RPCs';
  end if;
  if not has_function_privilege('service_role','public.register_merlo_payment_proof(uuid,text,uuid,text)','EXECUTE')
     or not has_function_privilege('service_role','public.review_merlo_transfer_payment(uuid,text,text,uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.assign_merlo_delivery_atomic(uuid,uuid,uuid)','EXECUTE') then
    raise exception 'service_role is missing payment or delivery RPC execution grants';
  end if;

  if to_regprocedure('public.manage_merlo_courier_role_atomic(uuid,text,uuid)') is null then
    raise exception 'Atomic courier role management RPC is missing';
  end if;
  if has_function_privilege('anon','public.manage_merlo_courier_role_atomic(uuid,text,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.manage_merlo_courier_role_atomic(uuid,text,uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.manage_merlo_courier_role_atomic(uuid,text,uuid)','EXECUTE') then
    raise exception 'Courier role RPC grants are unsafe';
  end if;
  if position('for update' in lower(pg_get_functiondef(
       'public.assign_merlo_delivery_atomic(uuid,uuid,uuid)'::regprocedure))) = 0 then
    raise exception 'Courier eligibility is not locked during delivery assignment';
  end if;
  if position('for update' in lower(pg_get_functiondef(
       'public.manage_merlo_courier_role_atomic(uuid,text,uuid)'::regprocedure))) = 0 then
    raise exception 'Courier role changes are not serialized';
  end if;

  if exists (
    select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public'
      and c.relname in ('profiles','orders','merchant_orders','order_items',
        'transfer_payments','payment_proofs','delivery_assignments',
        'merchant_payment_accounts','platform_settings','whatsapp_event_outbox',
        '_backup_orders','_backup_merchant_orders')
      and not c.relrowsecurity
  ) then
    raise exception 'A sensitive commerce table is missing RLS';
  end if;
  if (to_regclass('public._backup_orders') is not null and (
        has_table_privilege('anon','public._backup_orders','SELECT')
        or has_table_privilege('authenticated','public._backup_orders','SELECT')
      )) or (to_regclass('public._backup_merchant_orders') is not null and (
        has_table_privilege('anon','public._backup_merchant_orders','SELECT')
        or has_table_privilege('authenticated','public._backup_merchant_orders','SELECT')
      )) then
    raise exception 'Backup transaction tables are readable by client roles';
  end if;
  if has_table_privilege('anon','public.platform_settings','UPDATE')
     or has_table_privilege('authenticated','public.platform_settings','UPDATE') then
    raise exception 'Client roles can modify platform payout settings';
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='whatsapp_event_outbox'
      and column_name='claimed_at' and data_type='timestamp with time zone'
  ) then
    raise exception 'WhatsApp outbox claim lease column is missing';
  end if;
  if position('claimed_at' in pg_get_functiondef(
       'public.claim_whatsapp_outbox_batch(integer)'::regprocedure)) = 0 then
    raise exception 'WhatsApp outbox claim function does not recover stale leases';
  end if;
  if has_function_privilege('anon',
       'public.claim_whatsapp_outbox_batch(integer)','EXECUTE')
     or has_function_privilege('authenticated',
       'public.claim_whatsapp_outbox_batch(integer)','EXECUTE') then
    raise exception 'Untrusted roles can claim WhatsApp outbox events';
  end if;
  if not has_function_privilege('service_role',
       'public.claim_whatsapp_outbox_batch(integer)','EXECUTE') then
    raise exception 'service_role cannot claim WhatsApp outbox events';
  end if;
  if position('is_demo' in pg_get_functiondef(
       'public.enqueue_whatsapp_order_created()'::regprocedure)) = 0 then
    raise exception 'Demo orders are not excluded from WhatsApp outbox';
  end if;
  if to_regprocedure('public.enqueue_whatsapp_payment_proof()') is null
     or to_regprocedure('public.enqueue_whatsapp_merchant_ready()') is null
     or to_regprocedure('public.enqueue_whatsapp_delivery_event()') is null then
    raise exception 'WhatsApp lifecycle enqueue functions are missing';
  end if;
  if position('is_demo' in pg_get_functiondef('public.enqueue_whatsapp_payment_proof()'::regprocedure)) = 0
     or position('is_demo' in pg_get_functiondef('public.enqueue_whatsapp_merchant_ready()'::regprocedure)) = 0
     or position('is_demo' in pg_get_functiondef('public.enqueue_whatsapp_delivery_event()'::regprocedure)) = 0 then
    raise exception 'Demo order suppression is missing from a WhatsApp lifecycle trigger';
  end if;
  if position('for update' in lower(pg_get_functiondef('public.refresh_merlo_order_payment_status()'::regprocedure))) = 0 then
    raise exception 'Concurrent payment status aggregation is not serialized';
  end if;
  if not exists (select 1 from pg_trigger where tgname='whatsapp_queue_payment_proof' and not tgisinternal)
     or not exists (select 1 from pg_trigger where tgname='whatsapp_queue_merchant_ready' and not tgisinternal)
     or not exists (select 1 from pg_trigger where tgname='whatsapp_queue_delivery_events' and not tgisinternal) then
    raise exception 'WhatsApp lifecycle triggers are missing';
  end if;

  if to_regclass('public.whatsapp_dispatch_settings') is null
     or not (select relrowsecurity from pg_class where oid='public.whatsapp_dispatch_settings'::regclass) then
    raise exception 'WhatsApp dispatch settings must exist with RLS enabled';
  end if;
  if has_table_privilege('anon','public.whatsapp_dispatch_settings','SELECT')
     or has_table_privilege('authenticated','public.whatsapp_dispatch_settings','SELECT')
     or has_table_privilege('anon','public.whatsapp_dispatch_settings','UPDATE')
     or has_table_privilege('authenticated','public.whatsapp_dispatch_settings','UPDATE') then
    raise exception 'Client roles can read or modify WhatsApp dispatch settings';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='whatsapp_event_outbox'
      and column_name='provider_message_id'
  ) then
    raise exception 'WhatsApp provider message id is not persisted';
  end if;
  if position('recipient_type' in pg_get_functiondef('public.enqueue_whatsapp_payment_proof()'::regprocedure))=0
     or position('recipient_type' in pg_get_functiondef('public.enqueue_whatsapp_delivery_event()'::regprocedure))=0 then
    raise exception 'WhatsApp lifecycle events are not split by recipient';
  end if;
  if exists (select 1 from pg_trigger where tgname='whatsapp_queue_order_created' and not tgisinternal) then
    raise exception 'An unsupported order-created WhatsApp event is still being queued';
  end if;
  if position('pg_advisory_xact_lock' in lower(pg_get_functiondef('public.enqueue_whatsapp_merchant_ready()'::regprocedure))) = 0 then
    raise exception 'Concurrent merchant-ready notification checks are not serialized';
  end if;
end $assert$;
