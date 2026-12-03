-- Reproducible source migration for the WhatsApp transactional outbox.
-- This migration already exists in the connected project history; it is included
-- here so clean local/CI databases can reproduce the hosted schema.
begin;

create table public.whatsapp_event_outbox (
  id uuid primary key default gen_random_uuid(),
  event_key text not null unique,
  event_type text not null check (event_type in (
    'order_created',
    'payment_proof_submitted',
    'all_merchants_ready',
    'courier_assigned',
    'delivery_picked_up',
    'delivery_delivered'
  )),
  order_id uuid not null references public.orders(id) on delete cascade,
  source_id uuid not null,
  payload jsonb not null default '{}'::jsonb,
  status text not null default 'pending'
    check (status in ('pending', 'processing', 'sent', 'failed')),
  attempts integer not null default 0,
  next_attempt_at timestamptz not null default now(),
  last_error text,
  created_at timestamptz not null default now(),
  processed_at timestamptz
);

alter table public.whatsapp_event_outbox enable row level security;

revoke all on table public.whatsapp_event_outbox from public, anon, authenticated;
grant all on table public.whatsapp_event_outbox to service_role;

create index whatsapp_event_outbox_pending_idx
  on public.whatsapp_event_outbox (status, next_attempt_at, created_at)
  where status in ('pending', 'failed');
create index whatsapp_event_outbox_order_id_idx
  on public.whatsapp_event_outbox (order_id);
create index whatsapp_event_outbox_ready_idx
  on public.whatsapp_event_outbox (next_attempt_at, created_at)
  where status in ('pending', 'failed');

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
    select fulfillment_type,is_demo into v_fulfillment,v_is_demo
    from public.orders where id=NEW.order_id;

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

create trigger whatsapp_queue_payment_proof
  after insert on public.payment_proofs
  for each row execute function public.enqueue_whatsapp_payment_proof();

create trigger whatsapp_queue_merchant_ready
  after update of status on public.merchant_orders
  for each row execute function public.enqueue_whatsapp_merchant_ready();

create trigger whatsapp_queue_delivery_events
  after insert or update on public.delivery_assignments
  for each row execute function public.enqueue_whatsapp_delivery_event();

commit;
