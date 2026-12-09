-- 2026-12-09 · Situazione rese dalla dashboard Tableau di Messaggerie (12_Dashboard Rese) al posto di Rese Digital.
--
-- Il robot serale (scripts/tableau.mjs con PARTE=rese, workflow "Tableau e mensili") scarica i CSV della dashboard
-- per il totale PDE e per ognuno dei suoi editori (filtro Editore "codice - nome"):
--   vista 'stato'      una riga per stato della resa (In lavorazione in libreria, Spedita o in magazzino MeLi,
--                      Lavorata) e per "Ultimi N mesi" 1..4: rese, clienti, copie dichiarate, valore lordo;
--                      il mese per mese si ottiene per differenza (rese, copie e valore; i clienti no);
--   vista 'dett_sped'  dettaglio delle spedite o in magazzino MeLi per tipo di cliente (Catene centralizzate, …);
--   vista 'dett_appr'  dettaglio delle rese in approvazione per tipo di cliente.
-- editore_cod = '' è il totale PDE come lo dà la dashboard. Si tengono 14 giorni.
-- Rese Digital (rese-sync) non serve più: si fermano i suoi job (le tabelle msg_rese* restano, si possono togliere).
-- Leggero: si può lanciare anche di giorno.

create table if not exists public.msg_rese_tableau (
  data date not null,                -- giorno in cui il robot l'ha letto
  editore_cod text not null,         -- '' = totale
  vista text not null,               -- stato | dett_sped | dett_appr
  stato text not null,
  n_mesi smallint not null default 0, -- 1..4 per 'stato' (ultimi N mesi), 0 per i dettagli
  dettaglio text not null default '', -- tipo di cliente nei dettagli
  rese integer not null default 0,
  clienti integer not null default 0,
  copie integer not null default 0,
  valore numeric not null default 0,
  primary key (data, editore_cod, vista, stato, n_mesi, dettaglio)
);
alter table public.msg_rese_tableau enable row level security;
revoke all on public.msg_rese_tableau from anon, authenticated;

-- Robot (edge function msg-import-automatico, azione "rese-tableau"): righe di un giorno per alcuni editori.
-- Sostituisce quelle già caricate per gli stessi editori nello stesso giorno; con p_fine toglie i giorni vecchi.
create or replace function public.msg_rese_tableau_carica(p_data date, p_righe jsonb, p_fine boolean default false)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer;
begin
  delete from public.msg_rese_tableau t
    where t.data = p_data and t.editore_cod in (select distinct coalesce(x->>'editore_cod', '') from jsonb_array_elements(p_righe) x);
  insert into public.msg_rese_tableau (data, editore_cod, vista, stato, n_mesi, dettaglio, rese, clienti, copie, valore)
    select p_data, coalesce(x->>'editore_cod', ''), x->>'vista', x->>'stato', coalesce((x->>'n_mesi')::smallint, 0),
           coalesce(x->>'dettaglio', ''), coalesce((x->>'rese')::integer, 0), coalesce((x->>'clienti')::integer, 0),
           coalesce((x->>'copie')::integer, 0), coalesce((x->>'valore')::numeric, 0)
    from jsonb_array_elements(p_righe) x
  on conflict do nothing;
  get diagnostics n = row_count;
  if p_fine then delete from public.msg_rese_tableau where data < p_data - 14; end if;
  return n;
end $function$;
revoke all on function public.msg_rese_tableau_carica(date, jsonb, boolean) from public, anon, authenticated;

-- Pagina: ultimo giorno letto. Senza editori il totale PDE; con gli editori la somma delle loro righe
-- (copie e valore si sommano; rese e clienti no, perché una resa può avere titoli di più editori: editori > 1 lo dice).
create or replace function public.msg_rese_tableau(p_codici text[] default null)
returns table (data date, vista text, stato text, n_mesi smallint, dettaglio text, rese bigint, clienti bigint, copie bigint, valore numeric, editori bigint)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(t.data) into d from public.msg_rese_tableau t where t.editore_cod = '';
  if d is null then return; end if;
  return query
    select d, t.vista, t.stato, t.n_mesi, t.dettaglio, sum(t.rese)::bigint, sum(t.clienti)::bigint, sum(t.copie)::bigint, sum(t.valore),
           count(distinct t.editore_cod)::bigint
    from public.msg_rese_tableau t
    where t.data = d and (case when p_codici is null then t.editore_cod = '' else t.editore_cod = any(p_codici) end)
    group by t.vista, t.stato, t.n_mesi, t.dettaglio;
end $function$;
revoke all on function public.msg_rese_tableau(text[]) from public, anon;
grant execute on function public.msg_rese_tableau(text[]) to authenticated;

-- Rese Digital non si legge più
do $$ begin
  perform cron.unschedule(jobname) from cron.job where jobname in ('rese-avvio', 'rese-prosegui');
end $$;
