-- 10/12/2026 (pomeriggio) - Fornito per data del DDT (foglio Avanzamento giornata di PDE Analisi).
-- Prova del 10/12 alle 15: il portale ordini Messaggerie riceve i DDT di un giorno soprattutto il giorno dopo
-- (alle 15 c'erano 40 righe con DDT del 10/12 e migliaia del 9/12), quindi la differenza tra le foto dei totali
-- (msg_portafoglio_foto) era in gran parte merce spedita il giorno prima. Ogni riga evasa ha DOCUMENTI_USCITA
-- ("numero DDT / riga - gg/mm/aaaa", più DDT separati da " · ", il più recente per primo) e il portale ordina per quel
-- campo: impegnato-sync con { ddt: true } (job pg_cron fornito-ddt, ogni 3 minuti di giorno, un giro all'ora) legge
-- le righe con copie evase degli ultimi 100 giorni dal DDT più recente all'indietro, finché la data del DDT è prima
-- del limite del giro (7 giorni: i DDT di un giorno arrivano nel portale nei giorni successivi, il 7/12 cresceva
-- ancora il 10/12; il primo giro, lanciato a mano con giorni_ddt 14, ha riempito due settimane). Le righe lette vanno in msg_fornito_ddt_righe; a fine giro i giorni coperti si
-- sostituiscono in msg_fornito_ddt (per giorno, tipo, editore e cliente). Copie = QTA_EVASO, valore = copie x
-- PREZZO_ATTUALE (prezzo di copertina). Una riga evasa in più volte va tutta sull'ultimo DDT.
-- Già applicato da Claude (migrazione msg_fornito_ddt). Solo tabelle nuove e funzioni.

create table if not exists public.msg_fornito_ddt_giro (
  id bigserial primary key,
  inizio timestamptz not null default now(),
  limite date not null,                 -- si leggono i DDT da questa data in poi
  next_row int not null default 0,
  letti int not null default 0,
  senza_ddt int not null default 0,     -- righe con copie evase ma senza data del DDT
  ultima_data date,                     -- data dell'ultimo DDT letto
  fine timestamptz,
  errore text
);
alter table public.msg_fornito_ddt_giro enable row level security;
revoke all on public.msg_fornito_ddt_giro from anon, authenticated;

create table if not exists public.msg_fornito_ddt_righe (
  giro bigint not null,
  chiave bigint not null,               -- CHIAVE_ORDINE_VENDITA (ordine + riga)
  data_ddt date not null,
  ddt text,
  tipo text,                            -- Novità / Rifornimento
  editore_cod text,
  editore_des text,
  cliente text,                         -- DEST_MERCI_COD
  copie numeric,
  valore numeric,
  primary key (giro, chiave)
);
alter table public.msg_fornito_ddt_righe enable row level security;
revoke all on public.msg_fornito_ddt_righe from anon, authenticated;

create table if not exists public.msg_fornito_ddt (
  data_ddt date not null,
  tipo text not null,
  editore_cod text not null,
  cliente text not null,
  editore_des text,
  righe int not null,
  copie numeric not null,
  valore numeric not null,
  giro bigint,
  primary key (data_ddt, tipo, editore_cod, cliente)
);
alter table public.msg_fornito_ddt enable row level security;
revoke all on public.msg_fornito_ddt from anon, authenticated;

-- Righe lette in una pagina (solo service role, da impegnato-sync). Le pagine possono ripetersi (DDT nuovi in cima
-- spostano le righe in giù): la chiave della riga le tiene una volta sola.
create or replace function public.msg_fornito_ddt_viste(p_giro bigint, p_righe jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into public.msg_fornito_ddt_righe as r (giro, chiave, data_ddt, ddt, tipo, editore_cod, editore_des, cliente, copie, valore)
  select p_giro, (x->>'chiave')::bigint, (x->>'data')::date, x->>'ddt', x->>'tipo', x->>'editore_cod', x->>'editore_des', x->>'cliente',
         (x->>'copie')::numeric, (x->>'valore')::numeric
  from jsonb_array_elements(p_righe) x
  on conflict (giro, chiave) do update set data_ddt = excluded.data_ddt, ddt = excluded.ddt, copie = excluded.copie, valore = excluded.valore;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.msg_fornito_ddt_viste(bigint, jsonb) from public, anon, authenticated;

-- Fine giro (solo service role): i giorni dal limite in poi si sostituiscono con quelli letti
create or replace function public.msg_fornito_ddt_chiudi(p_giro bigint)
returns int language plpgsql security definer set search_path = public as $$
declare n int; lim date;
begin
  select limite into lim from public.msg_fornito_ddt_giro where id = p_giro;
  delete from public.msg_fornito_ddt where data_ddt >= lim;
  insert into public.msg_fornito_ddt (data_ddt, tipo, editore_cod, cliente, editore_des, righe, copie, valore, giro)
  select r.data_ddt, coalesce(r.tipo, '?'), coalesce(r.editore_cod, '?'), coalesce(r.cliente, '?'), max(r.editore_des),
         count(*), sum(r.copie), round(sum(r.valore), 2), p_giro
  from public.msg_fornito_ddt_righe r where r.giro = p_giro and r.data_ddt >= lim
  group by 1, 2, 3, 4;
  get diagnostics n = row_count;
  update public.msg_fornito_ddt_giro set fine = now(), errore = null where id = p_giro;
  -- Pulizia: righe dei giri precedenti, giri e giorni vecchi
  delete from public.msg_fornito_ddt_righe where giro < p_giro;
  delete from public.msg_fornito_ddt_giro where inizio < now() - interval '7 days';
  delete from public.msg_fornito_ddt where data_ddt < current_date - 90;
  return n;
end $$;
revoke all on function public.msg_fornito_ddt_chiudi(bigint) from public, anon, authenticated;

-- Pagina: fornito per giorno del DDT (con i filtri del pannello: editori e clienti)
create or replace function public.msg_fornito_ddt_giorni(p_dal date, p_al date, p_codici text[] default null, p_clienti text[] default null)
returns table(data_ddt date, righe bigint, clienti bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select f.data_ddt, sum(f.righe)::bigint, count(distinct f.cliente)::bigint, sum(f.copie), sum(f.valore)
    from public.msg_fornito_ddt f
    where f.data_ddt between p_dal and p_al
      and (p_codici is null or f.editore_cod = any(p_codici))
      and (p_clienti is null or public._msg_impegnato_cli(f.cliente) = any(p_clienti))
    group by f.data_ddt order by f.data_ddt;
end $$;
revoke all on function public.msg_fornito_ddt_giorni(date, date, text[], text[]) from public, anon;
grant execute on function public.msg_fornito_ddt_giorni(date, date, text[], text[]) to authenticated;

-- Pagina: un giorno del DDT per editore, canale, gruppo, cliente o tipo
create or replace function public.msg_fornito_ddt_dettaglio(p_data date, p_livello text default 'editore', p_codici text[] default null, p_clienti text[] default null)
returns table(chiave text, nome text, dettaglio text, righe bigint, clienti bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    with r as (
      select f.*, public._msg_impegnato_cli(f.cliente) cli,
             coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public.msg_fornito_ddt f
      left join public.msg_clienti_gruppo g on g.codice_cliente = public._msg_impegnato_cli(f.cliente)
      where f.data_ddt = p_data
        and (p_codici is null or f.editore_cod = any(p_codici))
        and (p_clienti is null or public._msg_impegnato_cli(f.cliente) = any(p_clienti))
    ), k as (
      select r.*, case p_livello when 'cliente' then r.cli when 'gruppo' then r.gruppo when 'canale' then r.canale
                                 when 'tipo' then r.tipo else r.editore_cod end k
      from r
    )
    select k.k,
           case p_livello when 'cliente' then coalesce(max(k.ragione_sociale), 'Cliente ' || k.k)
                          when 'editore' then coalesce(max(k.editore_des), k.k) else k.k end,
           case p_livello when 'cliente' then concat_ws(' · ', max(k.citta), max(k.gruppo), max(k.canale)) when 'gruppo' then max(k.canale) else null end,
           sum(k.righe)::bigint, count(distinct k.cli)::bigint, sum(k.copie), sum(k.valore)
    from k group by k.k
    order by 7 desc
    limit 2000;
end $$;
revoke all on function public.msg_fornito_ddt_dettaglio(date, text, text[], text[]) from public, anon;
grant execute on function public.msg_fornito_ddt_dettaglio(date, text, text[], text[]) to authenticated;

-- Pagina: ultimo giro finito e giro in corso
create or replace function public.msg_fornito_ddt_stato()
returns table(ultimo_finito timestamptz, limite date, in_corso_dal timestamptz, letti int, senza_ddt int, errore text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select (select max(f.fine) from public.msg_fornito_ddt_giro f where f.fine is not null),
           (select f.limite from public.msg_fornito_ddt_giro f where f.fine is not null order by f.id desc limit 1),
           case when g.fine is null then g.inizio end, g.letti, g.senza_ddt, g.errore
    from public.msg_fornito_ddt_giro g order by g.id desc limit 1;
end $$;
revoke all on function public.msg_fornito_ddt_stato() from public, anon;
grant execute on function public.msg_fornito_ddt_stato() to authenticated;

-- Job: ogni 3 minuti dalle 6 alle 22 italiane (5-21 UTC); la funzione parte con un giro nuovo solo un'ora dopo il precedente
select cron.unschedule('fornito-ddt') where exists (select 1 from cron.job where jobname = 'fornito-ddt');
select cron.schedule('fornito-ddt', '*/3 5-21 * * *', $cron$
  select net.http_post(
    url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/impegnato-sync',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'impegnato_cron')),
    body := '{"ddt": true}'::jsonb,
    timeout_milliseconds := 150000);
$cron$);

notify pgrst, 'reload schema';
