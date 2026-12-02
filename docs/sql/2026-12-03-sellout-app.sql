-- 2026-12-03 · Sell-out Arianna + Amazon: tabella compatta e lettura dalle app.
--
-- 1. msg_sellout_giorno più leggera (con 93 giorni pesava 155 MB, due anni ~1,2 GB in un DB condiviso):
--    solo le righe con sell-out diverso da zero, niente copie fatturate (il sell-in c'è già dai file Messaggerie),
--    chiave (ean, data) per leggere i titoli di un editore o di una classifica, indice BRIN su data (pochi KB)
--    per sostituire i giorni ricaricati dal robot. Stima: ~200-250 MB per due anni.
-- 2. msg_sellout_titoli: copie per EAN in un elenco di giorni (PDE Analisi, colonna nella tabella Titoli).
-- 3. ed_sellout: totale dell'editore nel periodo e nelle stesse date dell'anno prima (Publisher Edition, Panoramica).
--
-- Da lanciare quando il robot "Tableau e mensili" non sta caricando (non tra le 20:30 e le 21:30; la tabella la
-- usa solo il robot). Dura qualche decina di secondi. Lo spazio delle righe tolte lo riusa la tabella stessa
-- (i giorni dello storico che arrivano le sere dopo); per restituirlo subito, a parte: vacuum full public.msg_sellout_giorno;
--
-- Prima versione (2/12 sera): creava una tabella nuova e la rinominava, ma l'editor SQL di Supabase ha dato
-- "relation msg_sellout_giorno_nuova does not exist" e ha annullato tutto. Questa modifica la tabella che c'è.

-- 1 ── tabella compatta (sulla tabella che c'è) ──────────────────────────────────────────────────────────────────
delete from public.msg_sellout_giorno where copie_sellout = 0;
drop index if exists public.msg_sellout_giorno_ean;
alter table public.msg_sellout_giorno drop constraint msg_sellout_giorno_pkey;
alter table public.msg_sellout_giorno drop column copie_fatturato;
alter table public.msg_sellout_giorno drop column caricato_il;
alter table public.msg_sellout_giorno rename column copie_sellout to copie;
alter table public.msg_sellout_giorno alter column copie drop default;
alter table public.msg_sellout_giorno add constraint msg_sellout_giorno_pkey primary key (ean, data);
create index if not exists msg_sellout_giorno_data on public.msg_sellout_giorno using brin (data);
comment on table public.msg_sellout_giorno is
  'Sell-out Arianna + Amazon (sommati) da Tableau Messaggerie, per EAN e giorno, solo copie diverse da zero. Robot "Tableau e mensili" (pde-analisi).';

-- Registro dei giorni caricati (una riga per giorno): copertura e ripartenza del robot senza contare la tabella grande
create table if not exists public.msg_sellout_caricati (
  data date primary key,
  righe integer not null default 0,
  copie bigint not null default 0,
  caricato_il timestamptz not null default now()
);
insert into public.msg_sellout_caricati (data, righe, copie)
  select data, count(*), sum(copie) from public.msg_sellout_giorno group by data
  on conflict (data) do nothing;
alter table public.msg_sellout_caricati enable row level security;

-- Il robot manda {data, ean, so, ft}: ft non si tiene più, le righe a zero si saltano.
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
  insert into public.msg_sellout_giorno as s (ean, data, copie)
  select r->>'ean', (r->>'data')::date, sum(coalesce((r->>'so')::numeric, 0))::integer
  from jsonb_array_elements(p_righe) r
  where r->>'ean' ~ '^\d{8,14}$' and coalesce((r->>'so')::numeric, 0) <> 0
  group by 1, 2
  on conflict (ean, data) do update set copie = excluded.copie;
  get diagnostics n = row_count;
  -- aggiorna il registro dei giorni toccati (anche quelli senza vendite: il robot non li riprova)
  insert into public.msg_sellout_caricati as c (data, righe, copie, caricato_il)
  select g, (select count(*) from public.msg_sellout_giorno s where s.data = g),
    coalesce((select sum(copie) from public.msg_sellout_giorno s where s.data = g), 0), now()
  from (select distinct (r->>'data')::date g from jsonb_array_elements(p_righe) r
        union select unnest(p_giorni)) x
  where g is not null
  on conflict (data) do update set righe = excluded.righe, copie = excluded.copie, caricato_il = now();
  return n;
end $function$;
revoke all on function public.msg_sellout_carica(jsonb, date[]) from public, anon, authenticated;
grant execute on function public.msg_sellout_carica(jsonb, date[]) to service_role;

-- Giorni già caricati, per il robot (dal registro)
drop function if exists public.msg_sellout_giorni();
create function public.msg_sellout_giorni()
returns table (data date, righe bigint, copie_sellout bigint)
language sql
security definer
set search_path to 'public'
as $function$
  select data, righe::bigint, copie from public.msg_sellout_caricati order by data;
$function$;
revoke all on function public.msg_sellout_giorni() from public, anon, authenticated;
grant execute on function public.msg_sellout_giorni() to service_role;

-- 2 ── PDE Analisi: copie per EAN nei giorni scelti (solo amministratori PDE, come msg_gfk) ─────────────────────
create or replace function public.msg_sellout_titoli(p_eans text[], p_date date[])
returns table (ean text, copie bigint)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return; end if;
  return query
  select s.ean, sum(s.copie)::bigint
  from public.msg_sellout_giorno s
  where s.ean = any(p_eans) and s.data = any(p_date)
  group by s.ean;
end $function$;
revoke all on function public.msg_sellout_titoli(text[], date[]) from public, anon;
grant execute on function public.msg_sellout_titoli(text[], date[]) to authenticated, service_role;

-- Fino a quale giorno c'è il sell-out (nota sotto la tabella)
create or replace function public.msg_sellout_copertura()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return null; end if;
  return (select jsonb_build_object('dal', min(data), 'al', max(data), 'giorni', count(*)) from public.msg_sellout_caricati where righe > 0);
end $function$;
revoke all on function public.msg_sellout_copertura() from public, anon;
grant execute on function public.msg_sellout_copertura() to authenticated, service_role;

-- 3 ── Publisher Edition: totale dell'editore nel periodo e nelle stesse date dell'anno prima ───────────────────
-- Valore a prezzo di copertina (msg_titoli.prezzo_copertina). dati_dal/dati_al: i giorni con sell-out dell'editore.
create or replace function public.ed_sellout(p_editore text, p_dal date, p_al date)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare v text := public._ed_codice(p_editore);
  d1 date := (p_dal - interval '1 year')::date; a1 date := (p_al - interval '1 year')::date;
begin
  if v is null then raise exception 'Accesso non autorizzato'; end if;
  return (select jsonb_build_object(
      'copie', coalesce(sum(s.copie) filter (where s.data between p_dal and p_al), 0),
      'valore', coalesce(sum(s.copie * coalesce(t.prezzo_copertina, 0)) filter (where s.data between p_dal and p_al), 0),
      'copie1', coalesce(sum(s.copie) filter (where s.data between d1 and a1), 0),
      'valore1', coalesce(sum(s.copie * coalesce(t.prezzo_copertina, 0)) filter (where s.data between d1 and a1), 0),
      'titoli', count(distinct s.ean) filter (where s.data between p_dal and p_al),
      'dati_dal', (select min(c.data) from public.msg_sellout_caricati c where c.righe > 0),
      'dati_al', (select max(c.data) from public.msg_sellout_caricati c where c.righe > 0))
    from public.msg_titoli t
    join public.msg_sellout_giorno s on s.ean = t.ean
    where t.codice_editore = v and (s.data between p_dal and p_al or s.data between d1 and a1));
end $function$;
revoke all on function public.ed_sellout(text, date, date) from public, anon;
grant execute on function public.ed_sellout(text, date, date) to authenticated, service_role;
