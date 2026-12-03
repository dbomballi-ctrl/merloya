-- Payout settings are public for reading but writable only through the admin Edge Function.
begin;

revoke all on table public.platform_settings from public, anon, authenticated;
grant select on table public.platform_settings to anon, authenticated;

commit;
