-- 2026-12-09 · Sellout per cliente, titolo e giorno (dati Arianna + Amazon).
--
-- Troppo grande per il database (il solo sellout per titolo e giorno pesa 410 MB): il robot serale
-- (scripts/tableau.mjs + scripts/sellout_clienti_parquet.py) lo scarica dal foglio Tableau
-- "PDE ANALISI sellout clienti" e lo salva in Parquet, un file per mese, nel bucket msg-parquet
-- (sellout_clienti/AAAA-MM.parquet: data, ean, codice_cliente, copie). Qui solo il registro dei mesi.
-- La pagina li legge con DuckDB quando ci sono filtri sui clienti, o per le tabelle Gruppi e Clienti.
-- Leggero: si può lanciare anche di giorno.

create table if not exists public.msg_sellout_clienti_mesi (
  mese date primary key,             -- primo giorno del mese
  percorso text not null,            -- sellout_clienti/AAAA-MM.parquet
  giorni date[] not null default '{}',
  righe integer not null default 0,
  copie bigint not null default 0,
  caricato timestamptz not null default now()
);
alter table public.msg_sellout_clienti_mesi enable row level security;
revoke all on public.msg_sellout_clienti_mesi from anon, authenticated;

-- Robot (edge function msg-import-automatico, service_role): giorni già salvati
create or replace function public.msg_sellout_clienti_giorni()
returns table (data date)
language sql
stable
security definer
set search_path to 'public'
as $function$
  select distinct unnest(m.giorni) from public.msg_sellout_clienti_mesi m order by 1;
$function$;
revoke all on function public.msg_sellout_clienti_giorni() from public, anon, authenticated;

-- Robot: registra (o aggiorna) un mese dopo averne caricato il Parquet
create or replace function public.msg_sellout_clienti_registra(p_mese date, p_percorso text, p_giorni date[], p_righe integer, p_copie bigint)
returns void
language sql
security definer
set search_path to 'public'
as $function$
  insert into public.msg_sellout_clienti_mesi (mese, percorso, giorni, righe, copie, caricato)
  values (date_trunc('month', p_mese)::date, p_percorso, p_giorni, p_righe, p_copie, now())
  on conflict (mese) do update set percorso = excluded.percorso, giorni = excluded.giorni, righe = excluded.righe,
    copie = excluded.copie, caricato = excluded.caricato;
$function$;
revoke all on function public.msg_sellout_clienti_registra(date, text, date[], integer, bigint) from public, anon, authenticated;

-- Pagina: i mesi che toccano il periodo [p_dal, p_al], con i giorni che contengono
create or replace function public.msg_sellout_clienti_file(p_dal date, p_al date)
returns table (mese date, percorso text, giorni date[], caricato timestamptz)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return; end if;
  return query select m.mese, m.percorso, m.giorni, m.caricato from public.msg_sellout_clienti_mesi m
    where m.mese <= p_al and (m.mese + interval '1 month')::date > p_dal order by 1;
end $function$;
revoke all on function public.msg_sellout_clienti_file(date, date) from public, anon;
grant execute on function public.msg_sellout_clienti_file(date, date) to authenticated;

-- Prezzo di copertina per EAN (per il valore del sellout calcolato nella pagina), solo i titoli con sellout
create or replace function public.msg_sellout_prezzi()
returns text
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return null; end if;
  return (select 'ean' || chr(9) || 'prezzo' || chr(10) || coalesce(string_agg(t.ean || chr(9) || coalesce(t.prezzo_copertina, 0)::text, chr(10)), '')
    from public.msg_titoli t where exists (select 1 from public.msg_sellout_titolo_mese s where s.ean = t.ean));
end $function$;
revoke all on function public.msg_sellout_prezzi() from public, anon;
grant execute on function public.msg_sellout_prezzi() to authenticated;
