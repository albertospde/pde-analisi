-- 23/12/2026: anche il giro di mezzogiorno del sellout lo avvia Supabase (prima solo lo schedule GitHub, che il 22/12
-- è partito alle 18:52 invece che alle 12). Lo schedule GitHub resta come riserva. Stesso token di tableau_mensili_avvia.
-- Leggero, si può lanciare di giorno. L'ultima riga lancia subito un giro "solo sellout" (circa 6 minuti).
-- L'input mezzogiorno esiste solo dopo il push di .github/workflows/tableau-mensili.yml.
create or replace function public.tableau_giro_avvia(p_giro text)
returns text language plpgsql security definer set search_path = public as $$
declare v_token text; v_req bigint;
begin
  if p_giro is null or p_giro not in ('mezzogiorno', 'solo_sellout') then raise exception 'giro non previsto: %', p_giro; end if;
  select value into v_token from public.app_secrets where name = 'github_pde_analisi_token';
  if coalesce(v_token, '') = '' then select value into v_token from public.app_secrets where name = 'github_giro_manager_token'; end if;
  if coalesce(v_token, '') = '' then return 'token GitHub mancante'; end if;
  select net.http_post(
    url := 'https://api.github.com/repos/albertospde/pde-analisi/actions/workflows/tableau-mensili.yml/dispatches',
    body := jsonb_build_object('ref', 'main', 'inputs', jsonb_build_object(p_giro, 'true')),
    headers := jsonb_build_object('Authorization', 'Bearer ' || v_token, 'Accept', 'application/vnd.github+json',
      'X-GitHub-Api-Version', '2022-11-28', 'User-Agent', 'pde-supabase-cron', 'Content-Type', 'application/json'),
    timeout_milliseconds := 30000) into v_req;
  return 'avvio richiesto: ' || p_giro || ' (richiesta net ' || v_req || ')';
end $$;
revoke all on function public.tableau_giro_avvia(text) from public, anon, authenticated;

-- 11 UTC = le 12 italiane (le 13 con l'ora legale), dal lunedì al sabato
select cron.schedule('tableau-mezzogiorno-avvio', '0 11 * * 1-6', $$select public.tableau_giro_avvia('mezzogiorno')$$);

-- Il giro di adesso
select public.tableau_giro_avvia('solo_sellout');
