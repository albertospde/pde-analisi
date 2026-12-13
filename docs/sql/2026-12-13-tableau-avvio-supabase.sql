-- 13/12/2026: il giro serale "Tableau e mensili" lo avvia Supabase (workflow_dispatch) alle 19:35 UTC.
-- GitHub ritardava lo schedule delle 19:30 UTC anche di 7-15 ore (il 12/12 partito alle 8:02 UTC del 13):
-- il sell-out di "ieri" non era ancora in Tableau e il job usciva in errore. Lo schedule GitHub resta come riserva
-- (un giro doppio rilegge gli stessi giorni, senza danni). Stesso token di msg_import_avvia.
create or replace function public.tableau_mensili_avvia()
returns text language plpgsql security definer set search_path = public as $$
declare v_token text; v_req bigint;
begin
  select value into v_token from public.app_secrets where name = 'github_pde_analisi_token';
  if coalesce(v_token, '') = '' then select value into v_token from public.app_secrets where name = 'github_giro_manager_token'; end if;
  if coalesce(v_token, '') = '' then return 'token GitHub mancante'; end if;
  select net.http_post(
    url := 'https://api.github.com/repos/albertospde/pde-analisi/actions/workflows/tableau-mensili.yml/dispatches',
    body := '{"ref":"main"}'::jsonb,
    headers := jsonb_build_object('Authorization', 'Bearer ' || v_token, 'Accept', 'application/vnd.github+json',
      'X-GitHub-Api-Version', '2022-11-28', 'User-Agent', 'pde-supabase-cron', 'Content-Type', 'application/json'),
    timeout_milliseconds := 30000) into v_req;
  return 'avvio richiesto (richiesta net ' || v_req || ')';
end $$;
revoke all on function public.tableau_mensili_avvia() from public, anon, authenticated;

select cron.schedule('tableau-mensili-avvio', '35 19 * * *', 'select public.tableau_mensili_avvia()');
