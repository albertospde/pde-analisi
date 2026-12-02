-- 2026-12-02 · Accesso a Tableau per il robot: serve anche la mail.
--
-- La prima pagina di Tableau (sso.online.tableau.com) vuole la mail; poi, scelta "Utenza del portale MeLi",
-- il portale vuole il suo nome utente e la password. Nel Vault: tableau_mail (nuovo), tableau_utente (nome
-- utente del portale MeLi), tableau_password. Li inserisce l'utente da Integrations › Vault.
create or replace function public.tableau_accesso()
returns jsonb
language sql
security definer
set search_path to 'public', 'vault'
as $function$
  select jsonb_build_object(
    'mail', (select decrypted_secret from vault.decrypted_secrets where name = 'tableau_mail'),
    'utente', (select decrypted_secret from vault.decrypted_secrets where name = 'tableau_utente'),
    'password', (select decrypted_secret from vault.decrypted_secrets where name = 'tableau_password'));
$function$;

revoke all on function public.tableau_accesso() from public, anon, authenticated;
grant execute on function public.tableau_accesso() to service_role;
