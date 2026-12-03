-- Enqueue one idempotent WhatsApp event for each real order.
begin;

create or replace function public.enqueue_whatsapp_order_created()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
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

commit;
