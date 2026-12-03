-- Atomic, serialized courier assignment for confirmed delivery orders.
begin;

create or replace function public.assign_merlo_delivery_atomic(
  p_order_id uuid,
  p_courier_id uuid,
  p_actor_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_order public.orders%rowtype;
  v_courier_role text;
  v_existing public.delivery_assignments%rowtype;
  v_assignment public.delivery_assignments%rowtype;
  v_merchant_count integer;
  v_ready_count integer;
begin
  if p_order_id is null or p_courier_id is null or p_actor_id is null then
    raise exception 'INVALID_ASSIGNMENT_PAYLOAD' using errcode='22023';
  end if;

  select * into v_order
  from public.orders
  where id=p_order_id
  for update;

  if not found then
    raise exception 'ORDER_NOT_FOUND' using errcode='P0002';
  end if;

  if not exists (
    select 1 from public.profiles
    where id=p_actor_id and role='admin'
  ) then
    raise exception 'ASSIGNMENT_FORBIDDEN' using errcode='42501';
  end if;

  if v_order.status <> 'confirmed' or v_order.fulfillment_type <> 'delivery' then
    raise exception 'ORDER_NOT_ASSIGNABLE' using errcode='22023';
  end if;

  select role into v_courier_role
  from public.profiles where id=p_courier_id;

  if v_courier_role is distinct from 'repartidor' then
    raise exception 'COURIER_NOT_ELIGIBLE' using errcode='22023';
  end if;

  perform 1
  from public.merchant_orders
  where order_id=p_order_id
  for update;

  select count(*),count(*) filter (where status='dispatched')
    into v_merchant_count,v_ready_count
  from public.merchant_orders
  where order_id=p_order_id;

  if v_merchant_count=0 or v_ready_count<>v_merchant_count then
    raise exception 'MERCHANTS_NOT_READY' using errcode='22023';
  end if;

  select * into v_existing
  from public.delivery_assignments
  where order_id=p_order_id
  for update;

  if found then
    if v_existing.status in ('picked_up','delivered') then
      raise exception 'DELIVERY_ALREADY_STARTED' using errcode='22023';
    end if;
    if v_existing.status='assigned' and v_existing.courier_id=p_courier_id then
      return jsonb_build_object(
        'id',v_existing.id,'order_id',v_existing.order_id,
        'courier_id',v_existing.courier_id,'status',v_existing.status,
        'assigned_at',v_existing.assigned_at,'replayed',true
      );
    end if;
    raise exception 'DELIVERY_ALREADY_ASSIGNED' using errcode='22023';
  end if;

  insert into public.delivery_assignments(
    order_id,courier_id,assigned_by,status,assigned_at
  )
  values (p_order_id,p_courier_id,p_actor_id,'assigned',now())
  returning * into v_assignment;

  return jsonb_build_object(
    'id',v_assignment.id,'order_id',v_assignment.order_id,
    'courier_id',v_assignment.courier_id,'status',v_assignment.status,
    'assigned_at',v_assignment.assigned_at,'replayed',false
  );
end;
$function$;

revoke all on function public.assign_merlo_delivery_atomic(uuid,uuid,uuid)
  from public, anon, authenticated;
grant execute on function public.assign_merlo_delivery_atomic(uuid,uuid,uuid)
  to service_role;

commit;
