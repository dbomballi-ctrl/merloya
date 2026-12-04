-- Keep the default aligned with merchant_orders_status_check.
ALTER TABLE public.merchant_orders
  ALTER COLUMN status SET DEFAULT 'awaiting_transfers';
