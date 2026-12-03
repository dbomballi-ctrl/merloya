-- Serialize courier role changes with assignment creation.
begin;

create or replace function public.manage_merlo_courier_role_atomic(
  p_user_id uuid,
  p_action text,
  p_actor_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_actor_role text;
  v_target_role text;
begin
  if p_user_id is null or p_actor_id is null
     or p_action not in ('promote','demote') then
    raise exception 'INVALID_COURIER_ROLE_PAYLOAD' using errcode='22023';
  end if;

  select role into v_actor_role
  from public.profiles where id=p_actor_id;

  if v_actor_role is distinct from 'admin' then
    raise exception 'COURIER_ROLE_FORBIDDEN' using errcode='42501';
  end if;

  select role into v_target_role
  from public.profiles where id=p_user_id
  for update;

  if not found then
    raise exception 'COURIER_PROFILE_NOT_FOUND' using errcode='P0002';
  end if;

  if p_action='promote' then
    if v_target_role is distinct from 'usuario' then
      raise exception 'COURIER_ROLE_CONFLICT' using errcode='22023';
    end if;
    update public.profiles set role='repartidor'
    where id=p_user_id and role='usuario';
    return jsonb_build_object('user_id',p_user_id,'role','repartidor');
  end if;

  if v_target_role is distinct from 'repartidor' then
    raise exception 'COURIER_ROLE_CONFLICT' using errcode='22023';
  end if;

  if exists (
    select 1 from public.delivery_assignments
    where courier_id=p_user_id and status in ('assigned','picked_up')
  ) then
    raise exception 'COURIER_HAS_ACTIVE_ASSIGNMENTS' using errcode='22023';
  end if;

  update public.profiles set role='usuario'
  where id=p_user_id and role='repartidor';

  return jsonb_build_object('user_id',p_user_id,'role','usuario');
end;
$function$;

revoke all on function public.manage_merlo_courier_role_atomic(uuid,text,uuid)
  from public, anon, authenticated;
grant execute on function public.manage_merlo_courier_role_atomic(uuid,text,uuid)
  to service_role;

commit;
