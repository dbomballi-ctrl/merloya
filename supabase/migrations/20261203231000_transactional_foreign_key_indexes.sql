-- Explicit indexes for high-volume order, payment, delivery and outbox access paths.
begin;

create index if not exists checkout_idempotency_created_idx
  on public.checkout_idempotency(created_at);
create index if not exists checkout_idempotency_order_id_idx
  on public.checkout_idempotency(order_id);

create index if not exists delivery_assignments_assigned_by_idx
  on public.delivery_assignments(assigned_by);
create index if not exists delivery_assignments_courier_idx
  on public.delivery_assignments(courier_id,assigned_at desc);

create index if not exists merchant_orders_delivery_rate_tier_id_idx
  on public.merchant_orders(delivery_rate_tier_id);
create index if not exists merchant_orders_merchant_created_idx
  on public.merchant_orders(merchant_id,created_at desc);

create index if not exists order_items_merchant_order_id_idx
  on public.order_items(merchant_order_id);
create index if not exists order_items_product_id_idx
  on public.order_items(product_id);

create index if not exists orders_customer_created_idx
  on public.orders(customer_id,created_at desc);

-- The hosted legacy schema has rider_id; clean rebuild fixtures may not.
do $conditional_index$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='orders' and column_name='rider_id'
  ) then
    create index if not exists orders_rider_id_idx on public.orders(rider_id);
  end if;
end $conditional_index$;

create index if not exists payment_proofs_payment_id_idx
  on public.payment_proofs(payment_id);
create index if not exists payment_proofs_uploaded_by_idx
  on public.payment_proofs(uploaded_by);

create index if not exists transfer_payments_merchant_idx
  on public.transfer_payments(merchant_id,created_at desc);
create index if not exists transfer_payments_merchant_order_id_idx
  on public.transfer_payments(merchant_order_id);
create index if not exists transfer_payments_order_idx
  on public.transfer_payments(order_id);
create index if not exists transfer_payments_reviewed_by_idx
  on public.transfer_payments(reviewed_by);

create index if not exists whatsapp_event_outbox_order_id_idx
  on public.whatsapp_event_outbox(order_id);
create index if not exists whatsapp_event_outbox_pending_idx
  on public.whatsapp_event_outbox(status,next_attempt_at,created_at)
  where status in ('pending','failed');
create index if not exists whatsapp_event_outbox_ready_idx
  on public.whatsapp_event_outbox(next_attempt_at,created_at)
  where status in ('pending','failed');
create index if not exists whatsapp_outbox_processing_lease_idx
  on public.whatsapp_event_outbox(claimed_at)
  where status='processing';

commit;
