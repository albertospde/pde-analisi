-- 10/12/2026 - Evaso della giornata riga per riga (foglio Avanzamento giornata di PDE Analisi).
-- Il portale ordini Messaggerie non dice quando una riga è stata evasa e non filtra per data del documento d'uscita.
-- impegnato-sync con { coda: true } (job pg_cron evasioni-coda, ogni 3 minuti di giorno: un giro all'ora) rilegge le
-- righe pronte a partire (stati 1-Inserito, 2-Pianificato, 3-Completo, 4-Pallettizzato e 0-In trasmissione con
-- impegnato) e le tiene in msg_evasioni_coda. Le righe che a fine giro non sono più in coda si cercano per numero
-- d'ordine: se sono spedite si segnano uscite con le copie evase e il valore (copie evase x prezzo di copertina).
-- Il totale del fornito di oggi resta quello delle foto ogni 15 minuti (msg_portafoglio_foto), ora su un anno di ordini.
-- Da lanciare nell'editor SQL di Supabase. Solo tabelle nuove e funzioni: si può lanciare anche di giorno.

create table if not exists public.msg_evasioni_coda (
  chiave bigint primary key,            -- CHIAVE_ORDINE_VENDITA (ordine + riga)
  n_ordine text not null,
  stato text,                           -- STATUS_CONSEGNA all'ultima lettura
  tipo text,                            -- Novità / Rifornimento
  editore_cod text,
  editore_des text,
  cliente text,                         -- DEST_MERCI_COD
  ean text,
  copie numeric,                        -- copie impegnate all'ultima lettura
  prezzo numeric,                       -- PREZZO_ATTUALE
  prima_vista timestamptz not null default now(),
  ultima_vista timestamptz not null default now(),
  giro bigint,                          -- ultimo giro in cui la riga era in coda
  uscita timestamptz,                   -- quando si è visto che non era più in coda
  esito text,                           -- spedita / inevasa / sparita
  stato_uscita text,
  copie_evase numeric,
  valore_evaso numeric
);
create index if not exists msg_evasioni_coda_uscita on public.msg_evasioni_coda (uscita) where uscita is not null;
create index if not exists msg_evasioni_coda_aperte on public.msg_evasioni_coda (giro) where uscita is null;
alter table public.msg_evasioni_coda enable row level security;
revoke all on public.msg_evasioni_coda from anon, authenticated;

create table if not exists public.msg_evasioni_giro (
  id bigserial primary key,
  inizio timestamptz not null default now(),
  fase int not null default 0,          -- indice della lettura (stati) in corso; oltre l'ultima: verifica delle uscite
  next_row int not null default 0,
  fine timestamptz,
  letti int not null default 0,
  usciti int not null default 0,
  errore text
);
alter table public.msg_evasioni_giro enable row level security;
revoke all on public.msg_evasioni_giro from anon, authenticated;

-- Righe lette in coda in questo giro (solo service role, da impegnato-sync)
create or replace function public.msg_evasioni_coda_viste(p_giro bigint, p_righe jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into public.msg_evasioni_coda as c (chiave, n_ordine, stato, tipo, editore_cod, editore_des, cliente, ean, copie, prezzo, giro)
  select (x->>'chiave')::bigint, x->>'n_ordine', x->>'stato', x->>'tipo', x->>'editore_cod', x->>'editore_des', x->>'cliente', x->>'ean',
         (x->>'copie')::numeric, (x->>'prezzo')::numeric, p_giro
  from jsonb_array_elements(p_righe) x
  on conflict (chiave) do update set stato = excluded.stato, copie = excluded.copie, prezzo = excluded.prezzo,
    ultima_vista = now(), giro = p_giro,
    -- Tornata in coda (letta male prima): di nuovo aperta
    uscita = null, esito = null, stato_uscita = null, copie_evase = null, valore_evaso = null;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.msg_evasioni_coda_viste(bigint, jsonb) from public, anon, authenticated;

-- Esito delle righe non più in coda, cercate per numero d'ordine (solo service role)
-- p_righe: [{chiave, stato, evaso}] di quelle trovate; p_chiavi: tutte quelle cercate (le non trovate diventano 'sparita')
create or replace function public.msg_evasioni_coda_esiti(p_giro bigint, p_righe jsonb, p_chiavi bigint[])
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with t as (
    select (x->>'chiave')::bigint chiave, x->>'stato' stato, coalesce((x->>'evaso')::numeric, 0) evaso
    from jsonb_array_elements(p_righe) x
  )
  update public.msg_evasioni_coda c set
    giro = case when t.stato ~ '^[0-4]-' then p_giro else c.giro end,
    ultima_vista = case when t.stato ~ '^[0-4]-' then now() else c.ultima_vista end,
    stato = case when t.stato ~ '^[0-4]-' then t.stato else c.stato end,
    uscita = case when t.stato ~ '^[0-4]-' then null else now() end,
    esito = case when t.stato ~ '^[0-4]-' then null when t.stato like '5-%' or t.evaso > 0 then 'spedita' else 'inevasa' end,
    stato_uscita = case when t.stato ~ '^[0-4]-' then null else t.stato end,
    copie_evase = case when t.stato ~ '^[0-4]-' then null else t.evaso end,
    valore_evaso = case when t.stato ~ '^[0-4]-' then null else round(t.evaso * coalesce(c.prezzo, 0), 2) end
  from t where c.chiave = t.chiave and c.uscita is null;
  get diagnostics n = row_count;
  update public.msg_evasioni_coda c set uscita = now(), esito = 'sparita'
  where c.chiave = any(p_chiavi) and c.uscita is null and c.giro < p_giro;
  -- Pulizia: uscite di più di 40 giorni fa
  delete from public.msg_evasioni_coda where uscita < now() - interval '40 days';
  return n;
end $$;
revoke all on function public.msg_evasioni_coda_esiti(bigint, jsonb, bigint[]) from public, anon, authenticated;

-- Pagina: righe evase in un giorno (ora italiana dell'uscita), per editore, canale, gruppo, cliente o ora
create or replace function public.msg_evasioni_giorno(p_data date, p_livello text default 'editore', p_codici text[] default null, p_clienti text[] default null)
returns table(chiave text, nome text, dettaglio text, righe bigint, clienti bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    with r as (
      select c.*, public._msg_impegnato_cli(c.cliente) cli, (c.uscita at time zone 'Europe/Rome') usc,
             coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public.msg_evasioni_coda c
      left join public.msg_clienti_gruppo g on g.codice_cliente = public._msg_impegnato_cli(c.cliente)
      where c.esito = 'spedita' and c.copie_evase > 0
        and c.uscita >= (p_data::timestamp at time zone 'Europe/Rome') and c.uscita < ((p_data + 1)::timestamp at time zone 'Europe/Rome')
        and (p_codici is null or c.editore_cod = any(p_codici))
        and (p_clienti is null or public._msg_impegnato_cli(c.cliente) = any(p_clienti))
    ), k as (
      select r.*, case p_livello when 'cliente' then r.cli when 'gruppo' then r.gruppo when 'canale' then r.canale
                                 when 'ora' then to_char(r.usc, 'HH24') else r.editore_cod end k
      from r
    )
    select k.k,
           case p_livello when 'cliente' then coalesce(max(k.ragione_sociale), 'Cliente ' || k.k)
                          when 'editore' then coalesce(max(k.editore_des), k.k) else k.k end,
           case p_livello when 'cliente' then concat_ws(' · ', max(k.citta), max(k.gruppo), max(k.canale)) when 'gruppo' then max(k.canale) else null end,
           count(*)::bigint, count(distinct k.cli)::bigint, sum(k.copie_evase), sum(k.valore_evaso)
    from k group by k.k
    order by case when p_livello = 'ora' then 0 else 1 end, case when p_livello = 'ora' then k.k end, 7 desc
    limit 2000;
end $$;
revoke all on function public.msg_evasioni_giorno(date, text, text[], text[]) from public, anon;
grant execute on function public.msg_evasioni_giorno(date, text, text[], text[]) to authenticated;

-- Pagina: ultimo giro della coda (quando, quante righe in coda)
create or replace function public.msg_evasioni_stato()
returns table(inizio timestamptz, fine timestamptz, letti int, usciti int, in_coda bigint, errore text, ultimo_finito timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select g.inizio, g.fine, g.letti, g.usciti, (select count(*) from public.msg_evasioni_coda where uscita is null), g.errore,
           (select max(f.fine) from public.msg_evasioni_giro f where f.fine is not null)
    from public.msg_evasioni_giro g order by g.id desc limit 1;
end $$;
revoke all on function public.msg_evasioni_stato() from public, anon;
grant execute on function public.msg_evasioni_stato() to authenticated;

-- Foto dei totali: anche l'inizio della finestra ordini, per confrontare solo foto con la stessa finestra
-- (dal 10/12/2026 la finestra è di un anno invece di 100 giorni)
drop function if exists public.msg_portafoglio_foto(date[]);
create function public.msg_portafoglio_foto(p_date date[])
returns table(data date, dal date, quando timestamptz, evaso_copie numeric, evaso_valore numeric, ordini_oggi integer, copie_oggi numeric, valore_oggi numeric, impegnato_copie numeric, prenotato_copie numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select f.data, f.dal, f.quando, f.evaso_copie, f.evaso_valore, f.ordini_oggi, f.copie_oggi, f.valore_oggi, f.impegnato_copie, f.prenotato_copie
    from public.msg_portafoglio_foto f
    where f.data = any(p_date) and f.evaso_copie is not null
    order by f.data, f.quando;
end $$;
revoke all on function public.msg_portafoglio_foto(date[]) from public, anon;
grant execute on function public.msg_portafoglio_foto(date[]) to authenticated;

-- Job: ogni 3 minuti dalle 6 alle 21 italiane (5-20 UTC); la funzione parte con un giro nuovo solo un'ora dopo il precedente
select cron.unschedule('evasioni-coda') where exists (select 1 from cron.job where jobname = 'evasioni-coda');
select cron.schedule('evasioni-coda', '*/3 5-20 * * *', $cron$
  select net.http_post(
    url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/impegnato-sync',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'impegnato_cron')),
    body := '{"coda": true}'::jsonb,
    timeout_milliseconds := 150000);
$cron$);

notify pgrst, 'reload schema';
