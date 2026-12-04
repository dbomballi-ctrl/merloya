-- Automated, authenticated dispatch for the WhatsApp transactional outbox.
-- The scheduler token is stored only in Supabase Vault, never in source control.
create extension if not exists supabase_vault with schema vault;
create extension if not exists pg_cron;

create or replace function public.verify_whatsapp_worker_cron_token(p_token text)
returns boolean
language sql
security definer
set search_path = ''
as $function$
  select coalesce(
    (
      select decrypted_secret = p_token
      from vault.decrypted_secrets
      where name = 'whatsapp_worker_cron_token'
      limit 1
    ),
    false
  );
$function$;

revoke all on function public.verify_whatsapp_worker_cron_token(text) from public, anon, authenticated;
grant execute on function public.verify_whatsapp_worker_cron_token(text) to service_role;
