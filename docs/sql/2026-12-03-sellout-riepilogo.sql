-- 2026-12-03 · Sellout (Arianna + Amazon) in evidenza: riepilogo per giorno ed editore e due RPC per grafici e indicatori.
--
-- Sommare msg_sellout_giorno (3,6 milioni di righe) su un anno intero costa ~12 s: troppo per le pagine (timeout 8 s)
-- e per l'istanza piccola. Quindi un riepilogo piccolo (giorno × editore, ~130 righe al giorno):
--   msg_sellout_editore_giorno(data, editore, codice_editore, titoli, copie, valore a prezzo di copertina)
-- - si aggiorna da solo quando il robot carica dei giorni (msg_sellout_carica);
-- - ogni domenica notte si ricalcola tutto (se un titolo cambia editore in msg_titoli);
-- - subito: gli ultimi 14 giorni (leggero); la notte dopo il lancio (5/12, 00:20) tutto lo storico, con un job una tantum.
-- RPC:
--   msg_sellout_serie(p_date, p_editori, p_ean): giorno per giorno, per PDE Analisi (indicatore e linea del grafico)
--   ed_sellout_serie(p_editore, p_dal, p_al): giorno per giorno, periodo e anno prima, per Publisher Edition

create table if not exists public.msg_sellout_editore_giorno (
  data date not null,
  editore text not null default '',          -- msg_titoli.editore ('' = EAN non in msg_titoli)
  codice_editore text not null default '',
  titoli integer not null,
  copie integer not null,
  valore numeric not null,
  primary key (data, editore, codice_editore)
);
create index if not exists msg_sellout_editore_giorno_cod on public.msg_sellout_editore_giorno (codice_editore, data);
alter table public.msg_sellout_editore_giorno enable row level security;
revoke all on public.msg_sellout_editore_giorno from anon, authenticated;

-- Ricalcola il riepilogo dei giorni dati (null = tutto lo storico)
create or replace function public._msg_sellout_riepiloga(p_giorni date[] default null)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer;
begin
  if p_giorni is null then
    truncate public.msg_sellout_editore_giorno;
  else
    delete from public.msg_sellout_editore_giorno where data = any(p_giorni);
  end if;
  insert into public.msg_sellout_editore_giorno (data, editore, codice_editore, titoli, copie, valore)
  select s.data, coalesce(t.editore, ''), coalesce(t.codice_editore, ''), count(*), sum(s.copie),
    sum(s.copie * coalesce(t.prezzo_copertina, 0))
  from public.msg_sellout_giorno s
  left join public.msg_titoli t on t.ean = s.ean
  where p_giorni is null or s.data = any(p_giorni)
  group by 1, 2, 3;
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function public._msg_sellout_riepiloga(date[]) from public, anon, authenticated;

-- Il caricamento del robot aggiorna anche il riepilogo dei giorni toccati
create or replace function public.msg_sellout_carica(p_righe jsonb, p_giorni date[] default null)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer; v_giorni date[];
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
  v_giorni := array(select distinct g from (select (r->>'data')::date g from jsonb_array_elements(p_righe) r
                                            union select unnest(p_giorni)) x where g is not null);
  -- registro dei giorni toccati (anche quelli senza vendite: il robot non li riprova)
  insert into public.msg_sellout_caricati as c (data, righe, copie, caricato_il)
  select g, (select count(*) from public.msg_sellout_giorno s where s.data = g),
    coalesce((select sum(copie) from public.msg_sellout_giorno s where s.data = g), 0), now()
  from unnest(v_giorni) g
  on conflict (data) do update set righe = excluded.righe, copie = excluded.copie, caricato_il = now();
  perform public._msg_sellout_riepiloga(v_giorni);
  return n;
end $function$;

-- PDE Analisi: sellout giorno per giorno nei giorni scelti, con i filtri editore o titolo
create or replace function public.msg_sellout_serie(p_date date[], p_editori text[] default null, p_ean text default null)
returns table (data date, copie bigint, valore numeric)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return; end if;
  if p_ean is not null then
    return query select s.data, sum(s.copie)::bigint, sum(s.copie * coalesce(t.prezzo_copertina, 0))
      from public.msg_sellout_giorno s left join public.msg_titoli t on t.ean = s.ean
      where s.ean = p_ean and s.data = any(p_date) group by 1 order by 1;
  else
    return query select g.data, sum(g.copie)::bigint, sum(g.valore)
      from public.msg_sellout_editore_giorno g
      where g.data = any(p_date) and (p_editori is null or g.editore = any(p_editori)) group by 1 order by 1;
  end if;
end $function$;
revoke all on function public.msg_sellout_serie(date[], text[], text) from public, anon;
grant execute on function public.msg_sellout_serie(date[], text[], text) to authenticated, service_role;

-- Publisher Edition: sellout dell'editore giorno per giorno, periodo e stesse date dell'anno prima
create or replace function public.ed_sellout_serie(p_editore text, p_dal date, p_al date)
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
  return (select coalesce(jsonb_agg(jsonb_build_object('data', x.data, 'copie', x.copie, 'valore', x.valore, 'prima', x.data < p_dal) order by x.data), '[]')
    from (select g.data, sum(g.copie) copie, sum(g.valore) valore
          from public.msg_sellout_editore_giorno g
          where g.codice_editore = v and (g.data between p_dal and p_al or g.data between d1 and a1)
          group by 1) x);
end $function$;
revoke all on function public.ed_sellout_serie(text, date, date) from public, anon;
grant execute on function public.ed_sellout_serie(text, date, date) to authenticated, service_role;

-- Subito: gli ultimi 14 giorni caricati (pochi secondi)
select public._msg_sellout_riepiloga(array(select data from public.msg_sellout_caricati order by data desc limit 14));

-- La notte del 5/12 alle 00:20: tutto lo storico, poi il job si cancella
create or replace function public._msg_sellout_riepiloga_storico()
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer;
begin
  n := public._msg_sellout_riepiloga(null);
  insert into public.sftp_esecuzioni (origine, ok, file_scaricati, messaggio)
  values ('importazione', true, 0, format('Sellout: riepilogo per giorno ed editore ricalcolato (%s righe)', n));
  perform cron.unschedule('msg-sellout-riepilogo-storico');
  return n || ' righe';
end $function$;
revoke all on function public._msg_sellout_riepiloga_storico() from public, anon, authenticated;

select cron.schedule('msg-sellout-riepilogo-storico', '20 23 4 12 *',
  $$set statement_timeout = '20min'; select public._msg_sellout_riepiloga_storico()$$);

-- Ogni domenica alle 04:30 (dopo il ricalcolo settimanale degli editori): tutto da capo
select cron.schedule('msg-sellout-riepilogo', '30 3 * * 0',
  $$set statement_timeout = '20min'; select public._msg_sellout_riepiloga(null)$$);
