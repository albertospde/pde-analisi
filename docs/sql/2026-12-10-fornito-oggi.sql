-- Avanzamento evasioni, riquadro "Oggi" (10/12/2026): fornito della giornata quasi in tempo reale e reso stimato.
--
-- Il portale ordini Messaggerie non dice quando una riga è stata evasa, ma dà in pochi secondi i totali del
-- portafoglio (/api/riepilogo-totali). impegnato-sync (azione "foto") li fotografa ogni 15 minuti:
--   - evaso_copie, evaso_valore: righe con QTA_EVASO > 0 (VAL_FR_LORDO_DEF_TOT = fornito lordo, a prezzo di copertina),
--     sugli ordini dei 100 giorni prima della giornata (finestra fissa per tutto il giorno);
--   - ordini_oggi, copie_oggi, valore_oggi: ordini arrivati oggi (DATA_E_ORA di oggi);
--   - impegnato e prenotato in copie.
-- Fornito di oggi = ultima foto − prima foto della giornata. Solo totale PDE (per editore servirebbe una chiamata
-- per editore). Il dettaglio resta quello del file PPSVMAGG del mattino dopo.
-- Reso: le letture Tableau delle rese titolo per titolo (stanotte e a mezzogiorno) lasciano i totali per stato in
-- msg_rese_titoli_storico: se in magazzino cala, sono state lavorate.
-- Da lanciare nell'editor SQL di Supabase. Leggero.

create table if not exists public.msg_portafoglio_foto (
  id bigserial primary key,
  quando timestamptz not null default now(),
  data date not null,
  dal date not null,                  -- inizio della finestra ordini (DATA_E_ORA)
  evaso_copie numeric, evaso_valore numeric,
  ordini_oggi integer, copie_oggi numeric, valore_oggi numeric,
  impegnato_copie numeric, prenotato_copie numeric,
  totali jsonb
);
create index if not exists msg_portafoglio_foto_data on public.msg_portafoglio_foto (data, quando);
alter table public.msg_portafoglio_foto enable row level security;
revoke all on public.msg_portafoglio_foto from anon, authenticated;

create table if not exists public.msg_rese_titoli_storico (
  quando timestamptz not null default now(),
  letto_il date not null,
  vista text not null,
  stato text not null,
  rese integer, copie bigint, valore numeric,
  primary key (quando, vista, stato)
);
alter table public.msg_rese_titoli_storico enable row level security;
revoke all on public.msg_rese_titoli_storico from anon, authenticated;

-- Carico delle rese titolo per titolo: come il 2026-12-10-rese-titoli.sql, più i totali per stato nello storico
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
    insert into public.msg_rese_titoli_storico (quando, letto_il, vista, stato, rese, copie, valore)
      select now(), p_data, p_vista,
             case when p_vista = 'appr' then 'approvazione' when protocollo = '' then 'viaggio' else 'magazzino' end,
             count(distinct resa_num), sum(copie), sum(valore)
      from public.msg_rese_titoli where vista = p_vista and letto_il = p_data
      group by 4;
    delete from public.msg_rese_titoli_storico where quando < now() - interval '120 days';
  end if;
  return n;
end $function$;
revoke all on function public.msg_rese_titoli_carica(date, text, jsonb, boolean, boolean) from public, anon, authenticated;

-- Foto dal robot (impegnato-sync, service role)
create or replace function public.msg_portafoglio_foto_salva(p_data date, p_dal date, p_tutti jsonb, p_evaso jsonb, p_oggi jsonb)
returns void
language sql
security definer
set search_path to 'public'
as $function$
  insert into public.msg_portafoglio_foto (data, dal, evaso_copie, evaso_valore, ordini_oggi, copie_oggi, valore_oggi,
      impegnato_copie, prenotato_copie, totali)
  values (p_data, p_dal,
    (p_evaso->>'EVASO_TOT')::numeric, (p_evaso->>'VAL_FR_LORDO_DEF_TOT')::numeric,
    coalesce((p_oggi->>'ORDINI')::integer, 0), coalesce((p_oggi->>'COPIE_TOT')::numeric, 0), coalesce((p_oggi->>'VAL_FR_LORDO_DEF_TOT')::numeric, 0),
    (p_tutti->>'IMPEGNATO_TOT')::numeric, (p_tutti->>'PRENOTATO_TOT')::numeric,
    jsonb_build_object('tutti', p_tutti, 'evaso', p_evaso, 'oggi', p_oggi));
  delete from public.msg_portafoglio_foto where data < current_date - 60;
$function$;
revoke all on function public.msg_portafoglio_foto_salva(date, date, jsonb, jsonb, jsonb) from public, anon, authenticated;

-- Pagina: foto di alcuni giorni (oggi e lo stesso giorno della settimana prima)
create or replace function public.msg_portafoglio_foto(p_date date[])
returns table (data date, quando timestamptz, evaso_copie numeric, evaso_valore numeric, ordini_oggi integer,
               copie_oggi numeric, valore_oggi numeric, impegnato_copie numeric, prenotato_copie numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select f.data, f.quando, f.evaso_copie, f.evaso_valore, f.ordini_oggi, f.copie_oggi, f.valore_oggi, f.impegnato_copie, f.prenotato_copie
    from public.msg_portafoglio_foto f
    where f.data = any(p_date) and f.evaso_copie is not null
    order by f.data, f.quando;
end $$;
revoke all on function public.msg_portafoglio_foto(date[]) from public, anon;
grant execute on function public.msg_portafoglio_foto(date[]) to authenticated;

-- Pagina: le ultime letture Tableau delle rese (totali per stato), per vedere quanto è stato lavorato tra una e l'altra
create or replace function public.msg_rese_titoli_storico(p_giorni integer default 3)
returns table (quando timestamptz, vista text, stato text, rese integer, copie bigint, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select s.quando, s.vista, s.stato, s.rese, s.copie, s.valore from public.msg_rese_titoli_storico s
    where s.quando > now() - make_interval(days => greatest(1, least(coalesce(p_giorni, 3), 30)))
    order by s.quando;
end $$;
revoke all on function public.msg_rese_titoli_storico(integer) from public, anon;
grant execute on function public.msg_rese_titoli_storico(integer) to authenticated;

-- Job: una foto ogni 15 minuti dalle 6 alle 21 italiane (5-20 UTC in inverno; con l'ora legale dalle 7 alle 22).
-- La chiamata dura circa 30 secondi (accesso al portale e tre totali).
select cron.unschedule('portafoglio-foto') where exists (select 1 from cron.job where jobname = 'portafoglio-foto');
select cron.schedule('portafoglio-foto', '*/15 5-20 * * *', $cmd$
  select net.http_post(
      url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/impegnato-sync',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'impegnato_cron')),
      body := '{"foto": true}'::jsonb,
      timeout_milliseconds := 120000)
$cmd$);

notify pgrst, 'reload schema';
