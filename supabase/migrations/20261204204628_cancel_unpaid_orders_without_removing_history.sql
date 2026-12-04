alter table public.transfer_payments drop constraint transfer_payments_status_check;
alter table public.transfer_payments add constraint transfer_payments_status_check
  check (status in ('awaiting_transfer','proof_submitted','verified','rejected','cancelled'));

CREATE OR REPLACE FUNCTION public.refresh_merlo_order_payment_status()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_order_id uuid;
begin
  v_order_id := coalesce(new.order_id, old.order_id);

  -- Concurrent reviews of separate transfer rows for one order must observe
  -- each other's committed status changes before setting the aggregate state.
  perform 1 from public.orders where id=v_order_id and status is distinct from 'cancelled' for update;
  if not found then
    if tg_op='DELETE' then return old; else return new; end if;
  end if;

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

create function public.cancel_merlo_unpaid_order(_order_id uuid, _actor_id uuid)
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_order public.orders%rowtype;
begin
  if not exists (select 1 from public.profiles where id = _actor_id and role = 'admin') then
    raise exception 'ORDER_CANCEL_FORBIDDEN' using errcode = '42501';
  end if;

  -- Payment review and proof submission take the payment row before touching the order.
  perform 1 from public.transfer_payments where order_id = _order_id order by id for update;
  select * into v_order from public.orders where id = _order_id for update;
  if not found then
    raise exception 'ORDER_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_order.status = 'cancelled' then
    return jsonb_build_object('order_id', _order_id, 'status', 'cancelled');
  end if;
  if v_order.status is distinct from 'awaiting_transfers'
     or not exists (select 1 from public.transfer_payments where order_id = _order_id)
     or exists (select 1 from public.transfer_payments where order_id = _order_id and status is distinct from 'awaiting_transfer')
     or exists (
       select 1 from public.payment_proofs pp join public.transfer_payments tp on tp.id = pp.payment_id
       where tp.order_id = _order_id
     )
     or exists (select 1 from public.delivery_assignments where order_id = _order_id)
     or exists (select 1 from public.merchant_orders where order_id = _order_id and status is distinct from 'awaiting_transfers')
  then
    raise exception 'ORDER_CANCEL_NOT_AVAILABLE' using errcode = '22023';
  end if;

  update public.orders set status = 'cancelled', updated_at = now() where id = _order_id;
  update public.merchant_orders set status = 'cancelled' where order_id = _order_id;
  update public.transfer_payments set status = 'cancelled' where order_id = _order_id;
  return jsonb_build_object('order_id', _order_id, 'status', 'cancelled');
end;
$$;
revoke all on function public.cancel_merlo_unpaid_order(uuid, uuid) from public, anon, authenticated;
grant execute on function public.cancel_merlo_unpaid_order(uuid, uuid) to service_role;
