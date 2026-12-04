-- Prepare recipient-specific WhatsApp events and a safe test-only dispatch gate.
begin;

alter table public.whatsapp_event_outbox
  add column if not exists provider_message_id text;

create table if not exists public.whatsapp_dispatch_settings (
  id boolean primary key default true check (id),
  test_mode boolean not null default true,
  allowed_recipients text[] not null default '{}'::text[],
  updated_at timestamptz not null default now()
);
alter table public.whatsapp_dispatch_settings enable row level security;
revoke all on table public.whatsapp_dispatch_settings from public, anon, authenticated;
grant all on table public.whatsapp_dispatch_settings to service_role;
insert into public.whatsapp_dispatch_settings(id,test_mode,allowed_recipients)
values (true,true,'{}'::text[])
on conflict (id) do nothing;

drop trigger if exists whatsapp_queue_order_created on public.orders;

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
    'payment_proof_submitted:customer:'||NEW.id::text,
    'payment_proof_submitted',v_order_id,NEW.id,
    jsonb_build_object(
      'recipient_type','customer','proof_id',NEW.id,'payment_id',NEW.payment_id,
      'merchant_order_id',v_merchant_order_id,'payee_type',v_payee_type,'merchant_id',v_merchant_id
    )
  ) on conflict(event_key) do nothing;

  if v_payee_type='merchant' and v_merchant_id is not null then
    insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
    values (
      'payment_proof_submitted:merchant:'||NEW.id::text,
      'payment_proof_submitted',v_order_id,NEW.id,
      jsonb_build_object(
        'recipient_type','merchant','proof_id',NEW.id,'payment_id',NEW.payment_id,
        'merchant_order_id',v_merchant_order_id,'payee_type',v_payee_type,'merchant_id',v_merchant_id
      )
    ) on conflict(event_key) do nothing;
  end if;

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
    perform pg_advisory_xact_lock(0, hashtext(NEW.order_id::text));
    select fulfillment_type,is_demo into v_fulfillment,v_is_demo
    from public.orders where id=NEW.order_id;

    if coalesce(v_is_demo,false) then return NEW; end if;

    if v_fulfillment='delivery'
       and not exists (
         select 1 from public.merchant_orders
         where order_id=NEW.order_id and status<>'dispatched'
       ) then
      insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
      values (
        'all_merchants_ready:'||NEW.order_id::text,
        'all_merchants_ready',NEW.order_id,NEW.order_id,
        jsonb_build_object('recipient_type','admin','order_id',NEW.order_id)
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
  v_merchant record;
begin
  select is_demo into v_is_demo from public.orders where id=NEW.order_id;
  if coalesce(v_is_demo,false) then return NEW; end if;

  if TG_OP='INSERT' then
    if NEW.status='assigned' and NEW.courier_id is not null then
      v_event:='courier_assigned';
      v_key:='courier_assigned:'||NEW.id::text||':'||NEW.courier_id::text;
      insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
      values (v_key,v_event,NEW.order_id,NEW.id,
        jsonb_build_object('recipient_type','courier','assignment_id',NEW.id,
          'order_id',NEW.order_id,'courier_id',NEW.courier_id))
      on conflict(event_key) do nothing;
    end if;
  else
    if NEW.status='assigned' and NEW.courier_id is not null
       and NEW.courier_id is distinct from OLD.courier_id then
      v_event:='courier_assigned';
      v_key:='courier_assigned:'||NEW.id::text||':'||NEW.courier_id::text;
      insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
      values (v_key,v_event,NEW.order_id,NEW.id,
        jsonb_build_object('recipient_type','courier','assignment_id',NEW.id,
          'order_id',NEW.order_id,'courier_id',NEW.courier_id))
      on conflict(event_key) do nothing;
    elsif OLD.status='assigned' and NEW.status='picked_up' then
      insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
      values (
        'delivery_picked_up:'||NEW.id::text,'delivery_picked_up',NEW.order_id,NEW.id,
        jsonb_build_object('recipient_type','customer','assignment_id',NEW.id,
          'order_id',NEW.order_id,'courier_id',NEW.courier_id)
      ) on conflict(event_key) do nothing;
    elsif OLD.status='picked_up' and NEW.status='delivered' then
      insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
      values (
        'delivery_delivered:customer:'||NEW.id::text,'delivery_delivered',NEW.order_id,NEW.id,
        jsonb_build_object('recipient_type','customer','assignment_id',NEW.id,
          'order_id',NEW.order_id,'courier_id',NEW.courier_id)
      ) on conflict(event_key) do nothing;

      for v_merchant in
        select id,merchant_id from public.merchant_orders where order_id=NEW.order_id
      loop
        insert into public.whatsapp_event_outbox(event_key,event_type,order_id,source_id,payload)
        values (
          'delivery_delivered:merchant:'||NEW.id::text||':'||v_merchant.id::text,
          'delivery_delivered',NEW.order_id,NEW.id,
          jsonb_build_object('recipient_type','merchant','assignment_id',NEW.id,
            'order_id',NEW.order_id,'courier_id',NEW.courier_id,
            'merchant_id',v_merchant.merchant_id,'merchant_order_id',v_merchant.id)
        ) on conflict(event_key) do nothing;
      end loop;
    end if;
  end if;
  return NEW;
end;
$function$;

revoke all on function public.enqueue_whatsapp_payment_proof() from public, anon, authenticated;
revoke all on function public.enqueue_whatsapp_merchant_ready() from public, anon, authenticated;
revoke all on function public.enqueue_whatsapp_delivery_event() from public, anon, authenticated;

commit;
