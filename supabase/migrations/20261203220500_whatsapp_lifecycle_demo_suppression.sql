-- Prevent every WhatsApp lifecycle event from being queued for demo orders.
begin;

create or replace function public.enqueue_whatsapp_payment_proof()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_order_id uuid;
  v_merchant_order_id uuid;
  v_payee_type text;
  v_merchant_id uuid;
  v_is_demo boolean;
begin
  select tp.order_id,tp.merchant_order_id,tp.payee_type,tp.merchant_id,o.is_demo
    into v_order_id,v_merchant_order_id,v_payee_type,v_merchant_id,v_is_demo
  from public.transfer_payments tp
  join public.orders o on o.id=tp.order_id
  where tp.id=NEW.payment_id;

  if v_order_id is null or coalesce(v_is_demo,false) then
    return NEW;
  end if;

  insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
  values (
    'payment_proof_submitted:'||NEW.id::text,
    'payment_proof_submitted',v_order_id,NEW.id,
    jsonb_build_object(
      'proof_id',NEW.id,'payment_id',NEW.payment_id,
      'merchant_order_id',v_merchant_order_id,'payee_type',v_payee_type,'merchant_id',v_merchant_id
    )
  ) on conflict(event_key) do nothing;
  return NEW;
end;
$function$;

create or replace function public.enqueue_whatsapp_merchant_ready()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_fulfillment text;
  v_is_demo boolean;
begin
  if NEW.status is distinct from OLD.status and NEW.status='dispatched' then
    -- Serialize readiness checks for all merchant suborders of the same parent order.
    select fulfillment_type,is_demo into v_fulfillment,v_is_demo
    from public.orders where id=NEW.order_id
    for update;

    if coalesce(v_is_demo,false) then
      return NEW;
    end if;

    if v_fulfillment='delivery'
       and not exists (
         select 1 from public.merchant_orders
         where order_id=NEW.order_id and status<>'dispatched'
       ) then
      insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
      values (
        'all_merchants_ready:'||NEW.order_id::text,
        'all_merchants_ready',NEW.order_id,NEW.order_id,
        jsonb_build_object('order_id',NEW.order_id)
      ) on conflict(event_key) do nothing;
    end if;
  end if;
  return NEW;
end;
$function$;

create or replace function public.enqueue_whatsapp_delivery_event()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_event text;
  v_key text;
  v_is_demo boolean;
begin
  select is_demo into v_is_demo from public.orders where id=NEW.order_id;
  if coalesce(v_is_demo,false) then
    return NEW;
  end if;

  if TG_OP='INSERT' then
    if NEW.status='assigned' and NEW.courier_id is not null then
      v_event:='courier_assigned';
      v_key:='courier_assigned:'||NEW.id::text||':'||NEW.courier_id::text;
    end if;
  else
    if NEW.status='assigned' and NEW.courier_id is not null
       and NEW.courier_id is distinct from OLD.courier_id then
      v_event:='courier_assigned';
      v_key:='courier_assigned:'||NEW.id::text||':'||NEW.courier_id::text;
    elsif OLD.status='assigned' and NEW.status='picked_up' then
      v_event:='delivery_picked_up';
      v_key:='delivery_picked_up:'||NEW.id::text;
    elsif OLD.status='picked_up' and NEW.status='delivered' then
      v_event:='delivery_delivered';
      v_key:='delivery_delivered:'||NEW.id::text;
    end if;
  end if;

  if v_event is not null then
    insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
    values (
      v_key,v_event,NEW.order_id,NEW.id,
      jsonb_build_object('assignment_id',NEW.id,'order_id',NEW.order_id,'courier_id',NEW.courier_id)
    ) on conflict(event_key) do nothing;
  end if;
  return NEW;
end;
$function$;

revoke all on function public.enqueue_whatsapp_payment_proof() from public, anon, authenticated;
revoke all on function public.enqueue_whatsapp_merchant_ready() from public, anon, authenticated;
revoke all on function public.enqueue_whatsapp_delivery_event() from public, anon, authenticated;

commit;
