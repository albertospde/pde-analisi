-- 2026-12-15 · Situazione rese calcolata da PDE (richiesta dell'utente del 15/12)
--
-- Perché: nella dashboard Tableau di Messaggerie restano aperte rese la cui merce è già stata registrata. Il cliente
-- spedisce senza il numero assegnato (o con un altro DDT), Messaggerie carica la merce lo stesso e quel numero non si
-- chiude più. La pagina abbina le rese aperte al reso dei file Messaggerie (cliente + EAN, dalla data del DDT) e tiene
-- come "in arrivo" solo le copie non ancora registrate di rese spedite negli ultimi 30 giorni.
--
-- Qui:
--  1. msg_reso_ddt: i DDT delle librerie registrati nei file PPSVMAGG (posizioni 99-106 delle righe di reso), uno per
--     giorno e cliente. Li scrive l'importazione automatica (azione "reso-ddt" di msg-import-automatico);
--  2. msg_rese_aperte_dati(): l'ultima lettura delle rese aperte, riga per riga, in forma compatta (testo con tab) per
--     il calcolo nella pagina (DuckDB sui Parquet, nessun lavoro sul database).
-- Leggero: si può lanciare anche di giorno.

create table if not exists public.msg_reso_ddt (
  data date not null,
  codice_cliente text not null,
  ddt text not null,                 -- come nel file: al massimo 8 caratteri
  copie integer not null default 0,
  primary key (data, codice_cliente, ddt)
);
create index if not exists msg_reso_ddt_cliente on public.msg_reso_ddt (codice_cliente, data);
alter table public.msg_reso_ddt enable row level security;
revoke all on public.msg_reso_ddt from anon, authenticated;

-- DDT di un file: p_righe = [[data, cliente, ddt, copie], ...]. Rilanciarla non raddoppia nulla. Si tengono 12 mesi
create or replace function public.msg_reso_ddt_carica(p_righe jsonb)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer;
begin
  insert into public.msg_reso_ddt (data, codice_cliente, ddt, copie)
    select (x->>0)::date, x->>1, x->>2, sum((x->>3)::integer)
    from jsonb_array_elements(coalesce(p_righe, '[]'::jsonb)) x
    where coalesce(x->>2, '') <> ''
    group by 1, 2, 3
  on conflict (data, codice_cliente, ddt) do update set copie = excluded.copie;
  get diagnostics n = row_count;
  delete from public.msg_reso_ddt where data < current_date - 365;
  return n;
end $function$;
revoke all on function public.msg_reso_ddt_carica(jsonb) from public, anon, authenticated;
grant execute on function public.msg_reso_ddt_carica(jsonb) to service_role;

-- DDT senza punteggiatura né zeri davanti: "012/2026" e "12-2026" sono lo stesso
create or replace function public._msg_ddt_chiave(p text)
returns text
language sql
immutable
set search_path to 'public'
as $function$ select ltrim(upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g')), '0') $function$;

create or replace function public._msg_senza_tab(p text)
returns text
language sql
immutable
set search_path to 'public'
as $function$ select regexp_replace(coalesce(p, ''), '[\t\r\n]+', ' ', 'g') $function$;

-- Rese aperte per la pagina. Colonne separate da tab, righe da a capo:
--   rese:   n, stato, resa, cliente, nome cliente, gruppo, ddt, data ddt, giorno in cui lo stesso DDT è stato registrato
--   righe:  n della resa, ean, copie, valore lordo in centesimi
--   titoli: ean, titolo, autore, codice editore
create or replace function public.msg_rese_aperte_dati()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare r jsonb;
begin
  if not public._is_admin_pde() then return null; end if;
  with f as materialized (
    select * from public._msg_rese_titoli_filtrate(null, null, null, null, null)
  ), k as materialized (
    select row_number() over (order by f.stato, f.resa_num, f.cliente_cod, f.ddt_num, f.data_ddt) n,
           f.stato, f.resa_num, f.cliente_cod, f.ddt_num, f.data_ddt, max(f.cliente_des) cliente_des, max(f.gruppo_des) gruppo_des
    from f group by f.stato, f.resa_num, f.cliente_cod, f.ddt_num, f.data_ddt
  ), v as (
    select k.n, min(d.data) visto
    from k join public.msg_reso_ddt d on d.codice_cliente = k.cliente_cod and d.data >= k.data_ddt - 10
      and public._msg_ddt_chiave(d.ddt) in (public._msg_ddt_chiave(k.ddt_num), public._msg_ddt_chiave(left(trim(k.ddt_num), 8)))
    where public._msg_ddt_chiave(k.ddt_num) <> ''
    group by k.n
  )
  select jsonb_build_object(
    'letto_il', (select max(f.letto_il) from f),
    'aggiornato', (select max(l.aggiornato) from public.msg_rese_titoli_letture l where l.vista = 'sped'),
    'rese', (select string_agg(concat_ws(E'\t', k.n, k.stato, public._msg_senza_tab(k.resa_num), k.cliente_cod, public._msg_senza_tab(k.cliente_des),
        public._msg_senza_tab(k.gruppo_des), public._msg_senza_tab(k.ddt_num), coalesce(k.data_ddt::text, ''), coalesce(v.visto::text, '')), E'\n' order by k.n)
      from k left join v on v.n = k.n),
    'righe', (select string_agg(concat_ws(E'\t', x.n, x.ean, x.copie, x.cent), E'\n') from (
        select k.n, f.ean, sum(f.copie) copie, round(sum(f.valore) * 100)::bigint cent
        from f join k on k.stato = f.stato and k.resa_num = f.resa_num and k.cliente_cod = f.cliente_cod and k.ddt_num = f.ddt_num
          and k.data_ddt is not distinct from f.data_ddt
        group by k.n, f.ean) x),
    'titoli', (select string_agg(concat_ws(E'\t', x.ean, public._msg_senza_tab(x.titolo), public._msg_senza_tab(x.autore), x.editore_cod), E'\n') from (
        select f.ean, max(f.titolo) titolo, max(f.autore) autore, max(f.editore_cod) editore_cod from f group by f.ean) x)
  ) into r;
  return r;
end $function$;
revoke all on function public.msg_rese_aperte_dati() from public, anon;
grant execute on function public.msg_rese_aperte_dati() to authenticated;
revoke all on function public._msg_ddt_chiave(text) from public, anon, authenticated;
revoke all on function public._msg_senza_tab(text) from public, anon, authenticated;

-- Controllo: deve rispondere "pronto"
select case when to_regclass('public.msg_reso_ddt') is not null and to_regprocedure('public.msg_rese_aperte_dati()') is not null
  then 'pronto' else 'manca qualcosa' end as esito;
