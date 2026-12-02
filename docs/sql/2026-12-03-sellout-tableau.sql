-- 2026-12-03 · Sell-out Arianna + Amazon da Tableau (Messaggerie), per giorno ed EAN.
--
-- Lo carica ogni notte il workflow GitHub "Tableau e mensili" (scripts/tableau.mjs): entra in Tableau Cloud con
-- l'utenza nel Vault di Supabase (vedi tableau_accesso sotto), scarica il CSV del foglio "PDE ANALISI sellout" (cartella Alberto_daRPP) e
-- lo manda qui a blocchi tramite la edge function msg-import-automatico (azione "sellout").
-- Il foglio dà per data ed EAN la quantità fatturata e la quantità venduta in cassa da Arianna e Amazon (sommate).
-- Una riga per (data, ean): ricaricare un giorno lo sostituisce.

create table if not exists public.msg_sellout_giorno (
  data date not null,
  ean text not null,
  copie_sellout integer not null default 0,
  copie_fatturato integer not null default 0,
  caricato_il timestamptz not null default now(),
  primary key (data, ean)
);
create index if not exists msg_sellout_giorno_ean on public.msg_sellout_giorno (ean, data);
alter table public.msg_sellout_giorno enable row level security;   -- nessuna policy: si legge con RPC

-- Sostituisce i giorni presenti in p_righe con le righe date. p_righe: [{data, ean, so, ft}]
create or replace function public.msg_sellout_carica(p_righe jsonb, p_giorni date[] default null)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer;
begin
  if p_giorni is not null then
    delete from public.msg_sellout_giorno where data = any(p_giorni);
  end if;
  insert into public.msg_sellout_giorno as s (data, ean, copie_sellout, copie_fatturato)
  select (r->>'data')::date, r->>'ean', coalesce((r->>'so')::numeric, 0)::integer, coalesce((r->>'ft')::numeric, 0)::integer
  from jsonb_array_elements(p_righe) r
  where r->>'ean' ~ '^\d{8,14}$'
  on conflict (data, ean) do update set copie_sellout = excluded.copie_sellout,
    copie_fatturato = excluded.copie_fatturato, caricato_il = now();
  get diagnostics n = row_count;
  return n;
end $function$;

revoke all on function public.msg_sellout_carica(jsonb, date[]) from public, anon, authenticated;
grant execute on function public.msg_sellout_carica(jsonb, date[]) to service_role;

-- Utenza Tableau per il robot: nel Vault di Supabase (segreti "tableau_utente" e "tableau_password", inseriti
-- dall'utente da Integrations › Vault), come la password dell'SFTP. La legge solo la edge function
-- msg-import-automatico (azione "tableau-accesso", con la chiave dell'import) per il workflow GitHub.
create or replace function public.tableau_accesso()
returns jsonb
language sql
security definer
set search_path to 'public', 'vault'
as $function$
  select jsonb_build_object(
    'utente', (select decrypted_secret from vault.decrypted_secrets where name = 'tableau_utente'),
    'password', (select decrypted_secret from vault.decrypted_secrets where name = 'tableau_password'));
$function$;

revoke all on function public.tableau_accesso() from public, anon, authenticated;
grant execute on function public.tableau_accesso() to service_role;

-- Giorni già caricati (per sapere da dove ripartire)
create or replace function public.msg_sellout_giorni()
returns table (data date, righe bigint, copie_sellout bigint)
language sql
security definer
set search_path to 'public'
as $function$
  select data, count(*), sum(copie_sellout) from public.msg_sellout_giorno group by data order by data;
$function$;

revoke all on function public.msg_sellout_giorni() from public, anon, authenticated;
grant execute on function public.msg_sellout_giorni() to service_role;
