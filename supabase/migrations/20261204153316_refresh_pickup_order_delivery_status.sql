create function public.refresh_pickup_order_delivery_status()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  perform 1
  from public.orders
  where id = new.order_id and fulfillment_type = 'pickup' and status = 'confirmed'
  for update;
  if not found then
    return new;
  end if;

  if not exists (
    select 1 from public.merchant_orders
    where order_id = new.order_id and status is distinct from 'delivered'
  ) then
    update public.orders set status = 'delivered', updated_at = now()
    where id = new.order_id;
  end if;
  return new;
end;
$$;

revoke all on function public.refresh_pickup_order_delivery_status() from public, anon, authenticated;

create trigger refresh_pickup_order_delivery_status
after update of status on public.merchant_orders
for each row
when (new.status = 'delivered' and old.status is distinct from new.status)
execute function public.refresh_pickup_order_delivery_status();
