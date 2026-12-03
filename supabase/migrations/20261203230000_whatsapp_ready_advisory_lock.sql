-- Serialize merchant readiness notifications without inverting order/suborder row locks.
begin;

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
    -- Advisory lock avoids a parent-order/suborder lock-order deadlock with
    -- the courier assignment transaction, which locks parent then suborders.
    perform pg_advisory_xact_lock(0, hashtext(NEW.order_id::text));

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

revoke all on function public.enqueue_whatsapp_merchant_ready()
  from public, anon, authenticated;

commit;
