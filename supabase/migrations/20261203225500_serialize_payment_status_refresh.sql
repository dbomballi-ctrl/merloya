-- Serialize order payment-state aggregation when multiple transfers are reviewed concurrently.
begin;

create or replace function public.refresh_merlo_order_payment_status()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_order_id uuid;
begin
  v_order_id := coalesce(new.order_id, old.order_id);

  -- Concurrent reviews of separate transfer rows for one order must observe
  -- each other's committed status changes before setting the aggregate state.
  perform 1 from public.orders where id=v_order_id for update;

  if exists (
    select 1 from public.transfer_payments
    where order_id=v_order_id and status='rejected'
  ) then
    update public.orders set status='payment_review',updated_at=now()
    where id=v_order_id;
  elsif exists (
    select 1 from public.transfer_payments
    where order_id=v_order_id and status<>'verified'
  ) then
    update public.orders set status='awaiting_transfers',updated_at=now()
    where id=v_order_id;
  else
    update public.orders set status='confirmed',updated_at=now()
    where id=v_order_id;
  end if;

  update public.merchant_orders mo
  set status=case
    when exists (
      select 1 from public.transfer_payments tp
      where tp.merchant_order_id=mo.id and tp.status='rejected'
    ) then 'payment_review'
    when exists (
      select 1 from public.transfer_payments tp
      where tp.merchant_order_id=mo.id and tp.status<>'verified'
    ) then 'awaiting_transfers'
    else 'confirmed'
  end
  where mo.order_id=v_order_id;

  if tg_op='DELETE' then return old; else return new; end if;
end;
$function$;

revoke all on function public.refresh_merlo_order_payment_status()
  from public, anon, authenticated;

commit;
