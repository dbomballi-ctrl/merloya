alter table public.merchant_orders add column if not exists shipping_settlement_proof_path text;

CREATE OR REPLACE FUNCTION public.confirm_merlo_shipping_settlement(_merchant_order_id uuid, _actor_id uuid, _proof_path text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_suborder public.merchant_orders%rowtype;
  v_order public.orders%rowtype;
  v_settled_at timestamptz;
  v_closed_at timestamptz;
begin
  select * into v_suborder from public.merchant_orders
  where id = _merchant_order_id and merchant_id = _actor_id;
  if not found or not exists (select 1 from public.profiles where id = _actor_id and role = 'comercio') then
    raise exception 'SETTLEMENT_FORBIDDEN' using errcode = '42501';
  end if;

  -- Use one parent lock for all merchants confirming the same order.
  select * into v_order from public.orders where id = v_suborder.order_id for update;
  select * into v_suborder from public.merchant_orders where id = _merchant_order_id for update;
  if not found or v_suborder.merchant_id is distinct from _actor_id then
    raise exception 'SETTLEMENT_FORBIDDEN' using errcode = '42501';
  end if;

  if v_suborder.shipping_settled_at is not null then
    return jsonb_build_object('shipping_settled_at', v_suborder.shipping_settled_at, 'closed_at', v_order.closed_at);
  end if;

  if v_order.status is distinct from 'delivered' or v_order.fulfillment_type is distinct from 'delivery'
     or coalesce(v_order.is_demo, false) or v_suborder.status is distinct from 'delivered'
     or coalesce(v_suborder.shipping_fee, 0) <= 0
     or exists (select 1 from public.transfer_payments tp where tp.merchant_order_id = v_suborder.id and tp.payee_type = 'merlo_ya')
     or not exists (
       select 1 from public.transfer_payments tp where tp.merchant_order_id = v_suborder.id
       and tp.payee_type = 'merchant' and tp.merchant_id = _actor_id and tp.status = 'verified'
       and tp.amount = coalesce(v_suborder.subtotal, 0) + v_suborder.shipping_fee
     ) then
    raise exception 'SETTLEMENT_NOT_AVAILABLE' using errcode = '22023';
  end if;

  if _proof_path is null or _proof_path !~ ('^' || _actor_id::text || '/' || _merchant_order_id::text || '/settlement-[0-9a-f-]+\.(pdf|png|jpg)$')
     or not exists (
       select 1 from storage.objects so
       where so.bucket_id = 'payment-proofs' and so.name = _proof_path and so.owner_id = _actor_id::text
         and so.metadata->>'mimetype' in ('application/pdf','image/png','image/jpeg')
         and case when so.metadata->>'size' ~ '^[0-9]{1,8}$' then (so.metadata->>'size')::integer between 1 and 5242880 else false end
     ) then
    raise exception 'SETTLEMENT_PROOF_REQUIRED' using errcode = '22023';
  end if;

  update public.merchant_orders set shipping_settled_at = now(), shipping_settlement_proof_path = _proof_path
  where id = _merchant_order_id returning shipping_settled_at into v_settled_at;

  if not exists (
    select 1 from public.merchant_orders mo
    where mo.order_id = v_order.id and mo.shipping_fee > 0 and mo.shipping_settled_at is null
      and exists (
        select 1 from public.transfer_payments tp where tp.merchant_order_id = mo.id
        and tp.payee_type = 'merchant' and tp.merchant_id = mo.merchant_id
        and tp.amount = coalesce(mo.subtotal, 0) + mo.shipping_fee
      )
      and not exists (
        select 1 from public.transfer_payments tp where tp.merchant_order_id = mo.id and tp.payee_type = 'merlo_ya'
      )
  ) then
    update public.orders set closed_at = coalesce(closed_at, now()), updated_at = now()
    where id = v_order.id returning closed_at into v_closed_at;
  end if;

  return jsonb_build_object('shipping_settled_at', v_settled_at, 'closed_at', v_closed_at);
end;
$function$;

revoke all on function public.confirm_merlo_shipping_settlement(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.confirm_merlo_shipping_settlement(uuid, uuid, text) to service_role;
drop function public.confirm_merlo_shipping_settlement(uuid, uuid);
