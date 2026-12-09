-- 2026-12-09 · Sellout per editore e Avanzamento evasioni per EAN, canale, gruppo e cliente.
--
-- 1. msg_sellout_editori(p_date): sellout (copie e valore) per codice editore nelle date scelte, dal riepilogo
--    msg_sellout_editore_giorno (leggero). Colonne Sellout della tabella Editori di PDE Analisi.
-- 2. msg_impegnato_righe: il portafoglio ordini Messaggerie sommato per fase (imp/pren), tipo, editore, stato, EAN e
--    cliente. La riempie impegnato-sync (v8) ogni mattina; tiene solo oggi e ieri (~80.000 righe al giorno).
-- 3. msg_impegnato_riepilogo / _stati e msg_prenotato_stati / _titoli_elenco con il filtro p_ean (facoltativo:
--    la pagina di prima continua a funzionare).
-- 4. msg_impegnato_clienti: impegnato e prenotato per canale, gruppo o cliente, con i filtri editori, EAN, canale e gruppo.
-- Tutto leggero: da lanciare quando si vuole, anche di giorno.

-- 1 ─ Sellout per editore
create or replace function public.msg_sellout_editori(p_date date[])
returns table (codice_editore text, copie bigint, valore numeric)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return; end if;
  return query select g.codice_editore, sum(g.copie)::bigint, sum(g.valore)
    from public.msg_sellout_editore_giorno g
    where g.data = any(p_date)
    group by 1;
end $function$;
revoke all on function public.msg_sellout_editori(date[]) from public, anon;
grant execute on function public.msg_sellout_editori(date[]) to authenticated;

-- 2 ─ Dettaglio del portafoglio ordini
create table if not exists public.msg_impegnato_righe (
  data date not null,
  fase text not null,              -- imp = impegnato, pren = prenotato
  tipo text not null,              -- Novità / Rifornimento
  editore_cod text not null,
  stato_consegna text not null,
  ean text not null default '',
  cliente text not null default '', -- DEST_MERCI_COD del portale
  copie numeric not null default 0,
  valore numeric not null default 0
);
create index if not exists msg_impegnato_righe_data_ed on public.msg_impegnato_righe (data, editore_cod);
create index if not exists msg_impegnato_righe_data_ean on public.msg_impegnato_righe (data, ean);
alter table public.msg_impegnato_righe enable row level security;
revoke all on public.msg_impegnato_righe from anon, authenticated;

-- Ultimo giorno con il giro chiuso e il dettaglio salvato (prima del primo giro v8: null)
create or replace function public._msg_impegnato_giorno_righe()
returns date
language sql
stable
security definer
set search_path to 'public'
as $function$
  select max(s.data) from public.msg_impegnato_stato s
  where s.fase = 'fatto' and exists (select 1 from public.msg_impegnato_righe r where r.data = s.data);
$function$;
revoke all on function public._msg_impegnato_giorno_righe() from public, anon, authenticated;

-- 3 ─ Riepiloghi con il filtro EAN
drop function if exists public.msg_impegnato_riepilogo(text[]);
create or replace function public.msg_impegnato_riepilogo(p_codici text[] default null, p_ean text default null)
returns table (data date, tipo text, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric, finito timestamptz, giorni integer)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  if p_ean is null then
    select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
    if d is null then return; end if;
    return query
      select d, i.tipo, sum(i.copie_impegnato), sum(i.valore_impegnato), sum(i.copie_prenotato), sum(i.valore_prenotato),
             (select s.finito from public.msg_impegnato_stato s where s.data = d), (select s.giorni from public.msg_impegnato_stato s where s.data = d)
      from public.msg_impegnato i
      where i.data = d and (p_codici is null or i.editore_cod = any(p_codici)) and i.stato_consegna not like '5-%'
      group by i.tipo;
  else
    d := public._msg_impegnato_giorno_righe();
    if d is null then return; end if;
    return query
      select d, r.tipo,
             coalesce(sum(r.copie) filter (where r.fase = 'imp'), 0), coalesce(sum(r.valore) filter (where r.fase = 'imp'), 0),
             coalesce(sum(r.copie) filter (where r.fase = 'pren'), 0), coalesce(sum(r.valore) filter (where r.fase = 'pren'), 0),
             (select s.finito from public.msg_impegnato_stato s where s.data = d), (select s.giorni from public.msg_impegnato_stato s where s.data = d)
      from public.msg_impegnato_righe r
      where r.data = d and r.ean = p_ean and (p_codici is null or r.editore_cod = any(p_codici)) and r.stato_consegna not like '5-%'
      group by r.tipo;
  end if;
end $function$;
revoke all on function public.msg_impegnato_riepilogo(text[], text) from public, anon;
grant execute on function public.msg_impegnato_riepilogo(text[], text) to authenticated;

drop function if exists public.msg_impegnato_stati(text[]);
create or replace function public.msg_impegnato_stati(p_codici text[] default null, p_ean text default null)
returns table (stato_consegna text, tipo text, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  if p_ean is null then
    select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
    if d is null then return; end if;
    return query
      select i.stato_consegna, i.tipo, sum(i.copie_impegnato), sum(i.valore_impegnato), sum(i.copie_prenotato), sum(i.valore_prenotato)
      from public.msg_impegnato i
      where i.data = d and (p_codici is null or i.editore_cod = any(p_codici))
      group by 1, 2;
  else
    d := public._msg_impegnato_giorno_righe();
    if d is null then return; end if;
    return query
      select r.stato_consegna, r.tipo,
             coalesce(sum(r.copie) filter (where r.fase = 'imp'), 0), coalesce(sum(r.valore) filter (where r.fase = 'imp'), 0),
             coalesce(sum(r.copie) filter (where r.fase = 'pren'), 0), coalesce(sum(r.valore) filter (where r.fase = 'pren'), 0)
      from public.msg_impegnato_righe r
      where r.data = d and r.ean = p_ean and (p_codici is null or r.editore_cod = any(p_codici))
      group by 1, 2;
  end if;
end $function$;
revoke all on function public.msg_impegnato_stati(text[], text) from public, anon;
grant execute on function public.msg_impegnato_stati(text[], text) to authenticated;

drop function if exists public.msg_prenotato_stati(text[]);
create or replace function public.msg_prenotato_stati(p_codici text[] default null, p_ean text default null)
returns table (stato_vendita_cod text, stato_vendita_des text, risposta_editore_cod text, risposta_editore_des text, titoli bigint, copie numeric, valore numeric)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  return query
    select t.stato_vendita_cod, max(t.stato_vendita_des), t.risposta_editore_cod, max(t.risposta_editore_des),
           count(*)::bigint, sum(t.copie_prenotato), sum(t.valore_prenotato)
    from public.msg_prenotato_titoli t
    where t.data = d and (p_codici is null or t.editore_cod = any(p_codici)) and (p_ean is null or t.ean = p_ean)
    group by t.stato_vendita_cod, t.risposta_editore_cod;
end $function$;
revoke all on function public.msg_prenotato_stati(text[], text) from public, anon;
grant execute on function public.msg_prenotato_stati(text[], text) to authenticated;

drop function if exists public.msg_prenotato_titoli_elenco(text[], text, text, integer);
create or replace function public.msg_prenotato_titoli_elenco(p_codici text[] default null, p_sv text default '1', p_re text default '1', p_limite integer default 300, p_ean text default null)
returns table (ean text, titolo text, autore text, editore_des text, data_pubblicazione date, copie numeric, valore numeric, righe integer, clienti integer, primo_ordine date)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  return query
    select t.ean, t.titolo, t.autore, t.editore_des, t.data_pubblicazione, t.copie_prenotato, t.valore_prenotato, t.righe, t.clienti, t.primo_ordine
    from public.msg_prenotato_titoli t
    where t.data = d and (p_codici is null or t.editore_cod = any(p_codici)) and (p_ean is null or t.ean = p_ean)
      and coalesce(t.stato_vendita_cod, '') = coalesce(p_sv, '') and coalesce(t.risposta_editore_cod, '') = coalesce(p_re, '')
    order by t.copie_prenotato desc, t.valore_prenotato desc
    limit least(greatest(p_limite, 1), 1000);
end $function$;
revoke all on function public.msg_prenotato_titoli_elenco(text[], text, text, integer, text) from public, anon;
grant execute on function public.msg_prenotato_titoli_elenco(text[], text, text, integer, text) to authenticated;

-- 4 ─ Spacchettato per canale, gruppo o cliente (spediti esclusi, come i box)
create or replace function public.msg_impegnato_clienti(p_livello text default 'canale', p_codici text[] default null, p_ean text default null,
  p_canale text default null, p_gruppo text default null)
returns table (chiave text, nome text, dettaglio text, clienti bigint, titoli bigint, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric, data date)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date := public._msg_impegnato_giorno_righe();
begin
  if not public._is_admin_pde() then return; end if;
  if d is null then return; end if;
  return query
    with r as (
      select r.fase, r.ean, r.copie, r.valore, r.cliente,
             coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public.msg_impegnato_righe r
      left join public.msg_clienti_gruppo g on g.codice_cliente = lpad(r.cliente, 8, '0')
      where r.data = d and r.stato_consegna not like '5-%'
        and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
    ), k as (
      select r.*, case p_livello when 'cliente' then r.cliente when 'gruppo' then r.gruppo else r.canale end k
      from r where (p_canale is null or r.canale = p_canale) and (p_gruppo is null or r.gruppo = p_gruppo)
    )
    select k.k,
           case p_livello when 'cliente' then coalesce(max(k.ragione_sociale), 'Cliente ' || k.k) else k.k end,
           case p_livello when 'cliente' then concat_ws(' · ', max(k.citta), max(k.gruppo), max(k.canale)) when 'gruppo' then max(k.canale) else null end,
           count(distinct k.cliente)::bigint, count(distinct k.ean)::bigint,
           coalesce(sum(k.copie) filter (where k.fase = 'imp'), 0), coalesce(sum(k.valore) filter (where k.fase = 'imp'), 0),
           coalesce(sum(k.copie) filter (where k.fase = 'pren'), 0), coalesce(sum(k.valore) filter (where k.fase = 'pren'), 0),
           d
    from k
    group by k.k
    order by 7 desc
    limit 2000;
end $function$;
revoke all on function public.msg_impegnato_clienti(text, text[], text, text, text) from public, anon;
grant execute on function public.msg_impegnato_clienti(text, text[], text, text, text) to authenticated;
