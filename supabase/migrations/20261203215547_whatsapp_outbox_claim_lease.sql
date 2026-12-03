-- Recover WhatsApp events abandoned by a crashed worker without allowing
-- concurrent workers to claim the same row.
begin;

alter table public.whatsapp_event_outbox
  add column if not exists claimed_at timestamptz;

create or replace function public.enqueue_whatsapp_order_created()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
  -- Demo orders must never trigger customer or merchant notifications.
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

create index if not exists whatsapp_outbox_processing_lease_idx
  on public.whatsapp_event_outbox (claimed_at)
  where status = 'processing';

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

  -- A worker that died while holding a claim must not strand the event forever.
  update public.whatsapp_event_outbox
  set status = 'failed',
      claimed_at = null,
      last_error = case
        when attempts >= 8 then 'Worker lease expired; retry limit reached'
        else 'Worker lease expired; event returned to retry queue'
      end,
      next_attempt_at = now()
  where status = 'processing'
    and claimed_at is not null
    and claimed_at < now() - interval '10 minutes';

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
      claimed_at = now(),
      processed_at = null,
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
