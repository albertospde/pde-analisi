-- 2026-12-10 · Rese aperte titolo per titolo dalla dashboard Tableau di Messaggerie (12_Dashboard Rese).
--
-- Il robot serale (scripts/tableau.mjs con PARTE=rese) scarica il foglio "Titoli/Cliente" delle due viste di dettaglio
-- (Scarica → Campi incrociati, interruttore On-Off su On, Ultimi N mesi = 6, tutti gli editori PDE):
--   vista 'sped'  Dettaglio rese spedite o in mag. MeLi: una riga per resa × destinatario × EAN, con protocollo di
--                 magazzino (vuoto = spedita, non ancora arrivata) e numero / data del DDT della libreria;
--   vista 'appr'  Dettaglio rese in approvazione: stesse colonne senza protocollo e DDT.
-- Ogni sera la lettura nuova sostituisce la vecchia (le rese aperte cambiano stato o escono quando sono lavorate).
-- msg_rese_titoli_letture dice qual è l'ultima lettura completa di ogni vista: la pagina legge solo quella.
-- Le rese lavorate non stanno qui: sono il reso dei file Messaggerie (msg_analisi_*), per giorno e per EAN.
-- Leggero: si può lanciare anche di giorno.

create table if not exists public.msg_rese_titoli (
  id bigserial primary key,
  letto_il date not null,             -- giorno della lettura
  vista text not null,                -- sped | appr
  resa_num text not null default '',
  cliente_cod text not null default '', -- destinatario merci, 8 cifre come in msg_clienti
  cliente_des text not null default '',
  gruppo_des text not null default '',
  committente text not null default '',
  editore_cod text not null default '',
  ean text not null default '',
  titolo text not null default '',
  autore text not null default '',
  protocollo text not null default '', -- protocollo di magazzino: vuoto = non ancora arrivata
  ddt_num text not null default '',
  data_ddt date,
  copie integer not null default 0,
  valore numeric not null default 0
);
create index if not exists msg_rese_titoli_vista on public.msg_rese_titoli (vista, letto_il);
alter table public.msg_rese_titoli enable row level security;
revoke all on public.msg_rese_titoli from anon, authenticated;

create table if not exists public.msg_rese_titoli_letture (
  vista text primary key,
  letto_il date not null,
  righe integer not null default 0,
  aggiornato timestamptz not null default now()
);
alter table public.msg_rese_titoli_letture enable row level security;
revoke all on public.msg_rese_titoli_letture from anon, authenticated;

-- Robot (edge function msg-import-automatico, azione "rese-titoli"): righe di una lettura, a blocchi.
-- p_inizio toglie quello che c'era già per lo stesso giorno e vista (rilancio); p_fine segna la lettura come completa
-- e toglie le letture vecchie di quella vista.
create or replace function public.msg_rese_titoli_carica(p_data date, p_vista text, p_righe jsonb,
  p_inizio boolean default false, p_fine boolean default false)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer := 0;
begin
  if p_vista not in ('sped', 'appr') then raise exception 'Vista non valida: %', p_vista; end if;
  if p_inizio then delete from public.msg_rese_titoli where vista = p_vista and letto_il = p_data; end if;
  insert into public.msg_rese_titoli (letto_il, vista, resa_num, cliente_cod, cliente_des, gruppo_des, committente,
      editore_cod, ean, titolo, autore, protocollo, ddt_num, data_ddt, copie, valore)
    select p_data, p_vista, coalesce(x->>'resa_num', ''), coalesce(x->>'cliente_cod', ''), coalesce(x->>'cliente_des', ''),
           coalesce(x->>'gruppo_des', ''), coalesce(x->>'committente', ''), coalesce(x->>'editore_cod', ''),
           coalesce(x->>'ean', ''), coalesce(x->>'titolo', ''), coalesce(x->>'autore', ''), coalesce(x->>'protocollo', ''),
           coalesce(x->>'ddt_num', ''), nullif(x->>'data_ddt', '')::date,
           coalesce((x->>'copie')::integer, 0), coalesce((x->>'valore')::numeric, 0)
    from jsonb_array_elements(coalesce(p_righe, '[]'::jsonb)) x;
  get diagnostics n = row_count;
  if p_fine then
    insert into public.msg_rese_titoli_letture (vista, letto_il, righe, aggiornato)
      select p_vista, p_data, count(*), now() from public.msg_rese_titoli where vista = p_vista and letto_il = p_data
    on conflict (vista) do update set letto_il = excluded.letto_il, righe = excluded.righe, aggiornato = excluded.aggiornato;
    delete from public.msg_rese_titoli where vista = p_vista and letto_il <> p_data;
  end if;
  return n;
end $function$;
revoke all on function public.msg_rese_titoli_carica(date, text, jsonb, boolean, boolean) from public, anon, authenticated;

-- Righe dell'ultima lettura completa con i filtri della pagina, già con lo stato:
--   'viaggio'      spedita dalla libreria, non ancora arrivata (senza protocollo di magazzino)
--   'magazzino'    arrivata nel magazzino MeLi, da lavorare
--   'approvazione' in attesa di autorizzazione (senza DDT: non segue il periodo)
-- Il periodo (p_dal, p_al) vale sulla data del DDT.
create or replace function public._msg_rese_titoli_filtrate(p_codici text[], p_ean text, p_clienti text[], p_dal date, p_al date)
returns table (stato text, resa_num text, cliente_cod text, cliente_des text, gruppo_des text, editore_cod text, ean text,
  titolo text, autore text, protocollo text, ddt_num text, data_ddt date, copie integer, valore numeric, letto_il date)
language sql
stable
security definer
set search_path to 'public'
as $function$
  select case when t.vista = 'appr' then 'approvazione' when t.protocollo = '' then 'viaggio' else 'magazzino' end,
         t.resa_num, t.cliente_cod, t.cliente_des, t.gruppo_des, t.editore_cod, t.ean, t.titolo, t.autore, t.protocollo,
         t.ddt_num, t.data_ddt, t.copie, t.valore, t.letto_il
  from public.msg_rese_titoli t
  join public.msg_rese_titoli_letture l on l.vista = t.vista and l.letto_il = t.letto_il
  where (p_codici is null or t.editore_cod = any(p_codici))
    and (p_ean is null or t.ean = p_ean)
    and (p_clienti is null or t.cliente_cod = any(p_clienti))
    and (t.vista = 'appr' or ((p_dal is null or t.data_ddt >= p_dal) and (p_al is null or t.data_ddt <= p_al)))
$function$;
revoke all on function public._msg_rese_titoli_filtrate(text[], text, text[], date, date) from public, anon, authenticated;

-- Pagina: per stato il totale (totale = true) e giorno per giorno sulla data del DDT
create or replace function public.msg_rese_titoli_riepilogo(p_codici text[] default null, p_ean text default null,
  p_clienti text[] default null, p_dal date default null, p_al date default null)
returns table (stato text, totale boolean, giorno date, rese bigint, clienti bigint, titoli bigint, copie bigint, valore numeric, letto_il date)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select f.stato, grouping(f.data_ddt) = 1, case when grouping(f.data_ddt) = 1 then null else f.data_ddt end,
           count(distinct f.resa_num)::bigint, count(distinct f.cliente_cod)::bigint, count(distinct f.ean)::bigint,
           sum(f.copie)::bigint, sum(f.valore), max(f.letto_il)
    from public._msg_rese_titoli_filtrate(p_codici, p_ean, p_clienti, p_dal, p_al) f
    group by grouping sets ((f.stato), (f.stato, f.data_ddt));
end $function$;
revoke all on function public.msg_rese_titoli_riepilogo(text[], text, text[], date, date) from public, anon;
grant execute on function public.msg_rese_titoli_riepilogo(text[], text, text[], date, date) to authenticated;

-- Pagina: elenco per titolo, per cliente o per resa (p_per), con copie e valore per stato; i primi p_limite per copie
create or replace function public.msg_rese_titoli_elenco(p_per text default 'titolo', p_codici text[] default null,
  p_ean text default null, p_clienti text[] default null, p_dal date default null, p_al date default null,
  p_limite integer default 300)
returns table (chiave text, nome text, sotto text, rese bigint, copie_viaggio bigint, copie_magazzino bigint,
  copie_approvazione bigint, valore_viaggio numeric, valore_magazzino numeric, valore_approvazione numeric, data_ddt date)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    with f as (select * from public._msg_rese_titoli_filtrate(p_codici, p_ean, p_clienti, p_dal, p_al)),
    k as (
      select case p_per when 'cliente' then f.cliente_cod when 'resa' then f.resa_num || '|' || f.cliente_cod else f.ean end as chiave,
             case p_per when 'cliente' then f.cliente_des when 'resa' then f.cliente_des else f.titolo end as nome,
             case p_per when 'cliente' then f.gruppo_des
                        when 'resa' then 'Resa ' || f.resa_num || coalesce(' · DDT ' || nullif(f.ddt_num, ''), '')
                        else concat_ws(' · ', f.ean, nullif(f.autore, ''), f.editore_cod) end as sotto,
             f.*
      from f)
    select k.chiave, max(k.nome), max(k.sotto), count(distinct k.resa_num)::bigint,
           coalesce(sum(k.copie) filter (where k.stato = 'viaggio'), 0)::bigint,
           coalesce(sum(k.copie) filter (where k.stato = 'magazzino'), 0)::bigint,
           coalesce(sum(k.copie) filter (where k.stato = 'approvazione'), 0)::bigint,
           coalesce(sum(k.valore) filter (where k.stato = 'viaggio'), 0),
           coalesce(sum(k.valore) filter (where k.stato = 'magazzino'), 0),
           coalesce(sum(k.valore) filter (where k.stato = 'approvazione'), 0),
           max(k.data_ddt)
    from k
    group by k.chiave
    order by sum(k.copie) desc, k.chiave
    limit greatest(1, least(coalesce(p_limite, 300), 2000));
end $function$;
revoke all on function public.msg_rese_titoli_elenco(text, text[], text, text[], date, date, integer) from public, anon;
grant execute on function public.msg_rese_titoli_elenco(text, text[], text, text[], date, date, integer) to authenticated;
