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

create or replace function public.enqueue_whatsapp_order_created()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
  if coalesce(new.is_demo, false) then
    return new;
  end if;

  insert into public.whatsapp_event_outbox
    (event_key, event_type, order_id, source_id, payload)
  values (
    'order_created:' || new.id::text,
    'order_created',
    new.id,
    new.id,
    jsonb_build_object(
      'order_id', new.id,
      'customer_id', new.customer_id,
      'fulfillment_type', new.fulfillment_type,
      'customer_phone', new.customer_phone,
      'is_demo', new.is_demo
    )
  )
  on conflict (event_key) do nothing;
  return new;
end;
$function$;

revoke all on function public.enqueue_whatsapp_order_created()
  from public, anon, authenticated;

create trigger whatsapp_queue_order_created
  after insert on public.orders
  for each row execute function public.enqueue_whatsapp_order_created();

create or replace function public.claim_whatsapp_outbox_batch(_batch_size integer default 10)
returns setof public.whatsapp_event_outbox
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
  if _batch_size is null or _batch_size < 1 or _batch_size > 50 then
    raise exception 'batch_size must be between 1 and 50';
  end if;

  return query
  with candidates as (
    select id
    from public.whatsapp_event_outbox
    where status in ('pending', 'failed')
      and next_attempt_at <= now()
      and attempts < 8
    order by next_attempt_at, created_at
    for update skip locked
    limit _batch_size
  )
  update public.whatsapp_event_outbox q
  set status = 'processing',
      attempts = q.attempts + 1,
      last_error = null
  from candidates c
  where q.id = c.id
  returning q.*;
end;
$function$;

revoke all on function public.claim_whatsapp_outbox_batch(integer)
  from public, anon, authenticated;
grant execute on function public.claim_whatsapp_outbox_batch(integer)
  to service_role;

commit;
