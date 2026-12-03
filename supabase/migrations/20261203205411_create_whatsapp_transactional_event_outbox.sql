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

commit;
