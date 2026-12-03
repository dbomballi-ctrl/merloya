-- Atomically claim a bounded batch; SKIP LOCKED prevents worker collisions.
begin;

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
