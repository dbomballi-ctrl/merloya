-- Stable customer-facing order code for WhatsApp tracking links.
begin;

alter table public.orders
  add column if not exists public_code text
  generated always as ('MY-' || upper(substr(replace(id::text,'-',''),1,8))) stored;

create unique index if not exists orders_public_code_uidx
  on public.orders(public_code);

commit;
