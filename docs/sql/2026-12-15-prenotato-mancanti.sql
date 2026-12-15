-- 15/12/2026 - Prenotato (foglio Avanzamento evasioni): titoli esclusi dal totale, data da cui il titolo manca,
-- segnalazioni degli account all'editore e avviso dei titoli da segnalare.
-- Da lanciare nell'editor SQL di Supabase, anche di giorno: tabelle piccole (circa 5.000 titoli) e funzioni.
-- Scrive solo la pagina, tramite le funzioni: le tabelle non hanno policy.

-- Titoli che l'editore non fornisce: fuori dai totali del prenotato finché non si ripristinano (valgono per tutti)
create table if not exists public.msg_prenotato_esclusi (
  ean text primary key, creato_da text, creato_il timestamptz not null default now());

-- Titoli con copie prenotate nell'ultimo giro. dal = ordine più vecchio in attesa, conservato finché il titolo resta
-- senza copie (il portafoglio copre solo 100 giorni: senza tabella la data scorrerebbe in avanti).
-- aperto = giorno del primo giro in cui si è visto: se il titolo arriva e poi manca di nuovo è un caso nuovo
create table if not exists public.msg_prenotato_mancanti (
  ean text primary key, dal date not null, aperto date not null, ultimo date not null);

-- Segnalazione all'editore; vale solo per il caso (aperto) in cui è stata fatta
create table if not exists public.msg_prenotato_segnalazioni (
  ean text primary key, aperto date not null, segnalato_il timestamptz, segnalato_da text,
  arrivo date, nota text, aggiornato_il timestamptz not null default now(), aggiornato_da text);

alter table public.msg_prenotato_esclusi enable row level security;
alter table public.msg_prenotato_mancanti enable row level security;
alter table public.msg_prenotato_segnalazioni enable row level security;

-- Porta avanti msg_prenotato_mancanti con i giri finiti non ancora letti (msg_prenotato_titoli tiene 7 giorni)
create or replace function public._msg_prenotato_mancanti_aggiorna() returns void
language plpgsql security definer set search_path to 'public' as $$
declare g date;
begin
  for g in select s.data from msg_impegnato_stato s
    where s.fase = 'fatto' and s.data > coalesce((select max(m.ultimo) from msg_prenotato_mancanti m), '2000-01-01')
      and exists (select 1 from msg_prenotato_titoli t where t.data = s.data) order by 1
  loop
    insert into msg_prenotato_mancanti as m (ean, dal, aperto, ultimo)
      select t.ean, coalesce(t.primo_ordine, g), g, g from msg_prenotato_titoli t where t.data = g and t.copie_prenotato > 0
      on conflict (ean) do update set dal = least(m.dal, excluded.dal), ultimo = excluded.ultimo;
    delete from msg_prenotato_mancanti where ultimo < g;
  end loop;
end $$;

-- Dati di gestione di un titolo: manca dal, giorni, segnalazione, ancora valida o no.
-- Segnalazione valida: fino alla data di arrivo, o per 7 giorni se la data non c'è; poi il titolo torna nell'avviso
create or replace function public._msg_prenotato_casi()
returns table(ean text, dal date, escluso boolean, segnalato_il timestamptz, segnalato_da text, arrivo date, nota text, valida boolean)
language sql stable security definer set search_path to 'public' as $$
  select m.ean, m.dal, x.ean is not null, s.segnalato_il, s.segnalato_da, s.arrivo, s.nota,
    coalesce(s.segnalato_il is not null and case when s.arrivo is not null then s.arrivo >= (now() at time zone 'Europe/Rome')::date
      else s.segnalato_il > now() - interval '7 days' end, false)
  from msg_prenotato_mancanti m left join msg_prenotato_esclusi x on x.ean = m.ean
    left join msg_prenotato_segnalazioni s on s.ean = m.ean and s.aperto = m.aperto;
$$;

-- Elenco dei titoli di uno stato (come msg_prenotato_titoli_elenco) con i dati di gestione
create or replace function public.msg_prenotato_gestione(p_codici text[] default null, p_sv text default '1', p_re text default '1',
  p_ean text default null, p_clienti text[] default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not _is_admin_pde() then return null; end if;
  return (select coalesce(jsonb_agg(to_jsonb(q) order by q.escluso, q.copie desc, q.valore desc), '[]'::jsonb) from (
    select e.*, t.editore_cod, n.editore, coalesce(x.ean is not null, false) escluso,
      greatest(coalesce(c.dal, e.primo_ordine), e.data_pubblicazione) dal, c.segnalato_il, c.segnalato_da, c.arrivo, c.nota, coalesce(c.valida, false) valida
    from msg_prenotato_titoli_elenco(p_codici, p_sv, p_re, 1000, p_ean, p_clienti) e
    left join msg_prenotato_titoli t on t.ean = e.ean and t.data = (select max(s.data) from msg_impegnato_stato s where s.fase = 'fatto')
    left join msg_titoli n on n.ean = e.ean left join _msg_prenotato_casi() c on c.ean = e.ean left join msg_prenotato_esclusi x on x.ean = e.ean) q);
end $$;

-- Avviso: titoli disponibili ma senza giacenza (stato vendita 1 o 2, risposta editore 1), non esclusi, oltre la soglia
-- di giorni e copie; più quelli già segnalati (valida = true), che la pagina conta a parte
create or replace function public.msg_prenotato_avviso(p_codici text[] default null, p_giorni integer default 7, p_copie integer default 10)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare d date; oggi date := (now() at time zone 'Europe/Rome')::date;
begin
  if not _is_admin_pde() then return null; end if;
  select max(s.data) into d from msg_impegnato_stato s where s.fase = 'fatto';
  return (select coalesce(jsonb_agg(to_jsonb(q) order by q.copie desc, q.valore desc), '[]'::jsonb) from (
    select t.ean, t.titolo, t.autore, t.editore_des, t.editore_cod, n.editore, t.data_pubblicazione, t.copie_prenotato copie, t.valore_prenotato valore,
      t.righe, t.clienti, t.primo_ordine, false escluso, greatest(coalesce(c.dal, t.primo_ordine), t.data_pubblicazione) dal,
      c.segnalato_il, c.segnalato_da, c.arrivo, c.nota, coalesce(c.valida, false) valida
    from msg_prenotato_titoli t left join msg_titoli n on n.ean = t.ean left join _msg_prenotato_casi() c on c.ean = t.ean
    where t.data = d and t.stato_vendita_cod in ('1', '2') and t.risposta_editore_cod = '1'
      and (p_codici is null or t.editore_cod = any(p_codici)) and not exists (select 1 from msg_prenotato_esclusi x where x.ean = t.ean)) q
    where q.valida or (q.copie >= p_copie and oggi - q.dal >= p_giorni));
end $$;

-- Esclusi con le copie da togliere dai totali: per stato del titolo (copie, valore) e, per i riquadri, divise tra
-- novità e rifornimento (senza gli spediti, come msg_impegnato_riepilogo)
create or replace function public.msg_prenotato_esclusi_elenco(p_codici text[] default null, p_ean text default null, p_clienti text[] default null)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare d date; dr date := _msg_impegnato_giorno_righe();
begin
  if not _is_admin_pde() then return null; end if;
  select max(s.data) into d from msg_impegnato_stato s where s.fase = 'fatto';
  return (select coalesce(jsonb_agg(to_jsonb(q) order by q.copie desc, q.titolo), '[]'::jsonb) from (
    select x.ean, x.creato_da, x.creato_il, coalesce(t.titolo, n.titolo) titolo, t.autore, t.editore_des, t.editore_cod, n.editore, t.data_pubblicazione,
      t.stato_vendita_cod sv, t.risposta_editore_cod re, t.primo_ordine, true escluso, greatest(coalesce(c.dal, t.primo_ordine), t.data_pubblicazione) dal,
      c.segnalato_il, c.segnalato_da, c.arrivo, c.nota, coalesce(c.valida, false) valida,
      coalesce(case when p_clienti is null then t.copie_prenotato else r.c end, 0) copie, coalesce(case when p_clienti is null then t.valore_prenotato else r.v end, 0) valore,
      coalesce(case when p_clienti is null then t.clienti else r.cli end, 0) clienti, coalesce(t.righe, 0) righe,
      coalesce(r.cn, 0) copie_nov, coalesce(r.vn, 0) valore_nov, coalesce(r.cr, 0) copie_rif, coalesce(r.vr, 0) valore_rif
    from msg_prenotato_esclusi x
    left join msg_prenotato_titoli t on t.ean = x.ean and t.data = d left join msg_titoli n on n.ean = x.ean left join _msg_prenotato_casi() c on c.ean = x.ean
    left join lateral (select sum(i.copie) c, sum(i.valore) v, count(distinct _msg_impegnato_cli(i.cliente)) cli,
        sum(i.copie) filter (where i.tipo = 'Novità' and i.stato_consegna not like '5-%') cn, sum(i.valore) filter (where i.tipo = 'Novità' and i.stato_consegna not like '5-%') vn,
        sum(i.copie) filter (where i.tipo <> 'Novità' and i.stato_consegna not like '5-%') cr, sum(i.valore) filter (where i.tipo <> 'Novità' and i.stato_consegna not like '5-%') vr
      from msg_impegnato_righe i where i.data = dr and i.ean = x.ean and i.fase = 'pren' and (p_clienti is null or _msg_impegnato_cli(i.cliente) = any(p_clienti))) r on true
    where (p_codici is null or t.editore_cod = any(p_codici)) and (p_ean is null or x.ean = p_ean)) q);
end $$;

-- Copie prenotate per titolo e cliente, per il secondo foglio dell'Excel: [ean, codice cliente, copie, valore]
create or replace function public.msg_prenotato_per_cliente(p_eans text[]) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare dr date := _msg_impegnato_giorno_righe();
begin
  if not _is_admin_pde() then return null; end if;
  return (select coalesce(jsonb_agg(jsonb_build_array(q.ean, q.cli, q.c, q.v) order by q.ean, q.c desc), '[]'::jsonb) from (
    select i.ean, _msg_impegnato_cli(i.cliente) cli, sum(i.copie) c, sum(i.valore) v
    from msg_impegnato_righe i where i.data = dr and i.fase = 'pren' and i.ean = any(p_eans) group by 1, 2) q);
end $$;

create or replace function public.msg_prenotato_escludi(p_eans text[], p_escluso boolean) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  if not coalesce(_is_admin_pde(), false) then raise exception 'non autorizzato'; end if;
  if p_escluso then
    insert into msg_prenotato_esclusi (ean, creato_da) select distinct e, auth.jwt() ->> 'email' from unnest(p_eans) e where e <> '' on conflict (ean) do nothing;
  else delete from msg_prenotato_esclusi where ean = any(p_eans); end if;
end $$;

-- Segnalazione. p_solo_spunta: cambia solo la spunta (anche su più titoli) e lascia nota e data, tranne una data già passata
create or replace function public.msg_prenotato_segnala(p_eans text[], p_segnalato boolean, p_arrivo date default null, p_nota text default null,
  p_solo_spunta boolean default false) returns void
language plpgsql security definer set search_path to 'public' as $$
declare chi text := auth.jwt() ->> 'email'; oggi date := (now() at time zone 'Europe/Rome')::date;
begin
  if not coalesce(_is_admin_pde(), false) then raise exception 'non autorizzato'; end if;
  perform _msg_prenotato_mancanti_aggiorna();
  -- Segnalazione di un caso precedente dello stesso titolo: si ricomincia da zero
  delete from msg_prenotato_segnalazioni s using msg_prenotato_mancanti m where s.ean = m.ean and s.aperto <> m.aperto and m.ean = any(p_eans);
  insert into msg_prenotato_segnalazioni as s (ean, aperto, segnalato_il, segnalato_da, arrivo, nota, aggiornato_da)
    select m.ean, m.aperto, case when p_segnalato then now() end, case when p_segnalato then chi end,
      case when not p_solo_spunta then p_arrivo end, case when not p_solo_spunta then nullif(trim(p_nota), '') end, chi
    from msg_prenotato_mancanti m where m.ean = any(p_eans)
  on conflict (ean) do update set
    segnalato_il = case when not p_segnalato then null when p_solo_spunta or s.segnalato_il is null or s.arrivo is distinct from excluded.arrivo then now() else s.segnalato_il end,
    segnalato_da = case when not p_segnalato then null when p_solo_spunta or s.segnalato_il is null then chi else s.segnalato_da end,
    arrivo = case when not p_solo_spunta then excluded.arrivo when p_segnalato and s.arrivo < oggi then null else s.arrivo end,
    nota = case when p_solo_spunta then s.nota else excluded.nota end, aggiornato_il = now(), aggiornato_da = chi;
end $$;

-- Impegnato per canale, gruppo e cliente: come prima (2026-12-10-impegnato-filtro-clienti.sql), senza il prenotato degli esclusi
create or replace function public.msg_impegnato_clienti(p_livello text default 'canale', p_codici text[] default null, p_ean text default null,
  p_canale text default null, p_gruppo text default null, p_clienti text[] default null)
returns table(chiave text, nome text, dettaglio text, clienti bigint, titoli bigint, copie_impegnato numeric, valore_impegnato numeric,
  copie_prenotato numeric, valore_prenotato numeric, data date)
language plpgsql stable security definer set search_path to 'public' as $$
#variable_conflict use_column
declare d date := public._msg_impegnato_giorno_righe();
begin
  if not public._is_admin_pde() then return; end if;
  if d is null then return; end if;
  return query
    with r as (
      select r.fase, r.ean, r.copie, r.valore, public._msg_impegnato_cli(r.cliente) cliente,
             coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public.msg_impegnato_righe r
      left join public.msg_clienti_gruppo g on g.codice_cliente = public._msg_impegnato_cli(r.cliente)
      where r.data = d and r.stato_consegna not like '5-%'
        and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
        and (p_clienti is null or public._msg_impegnato_cli(r.cliente) = any(p_clienti))
        and (r.fase <> 'pren' or not exists (select 1 from public.msg_prenotato_esclusi x where x.ean = r.ean))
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
end $$;

revoke all on function public._msg_prenotato_mancanti_aggiorna(), public._msg_prenotato_casi() from public, anon, authenticated;
revoke all on function public.msg_prenotato_gestione(text[], text, text, text, text[]), public.msg_prenotato_avviso(text[], integer, integer),
  public.msg_prenotato_esclusi_elenco(text[], text, text[]), public.msg_prenotato_per_cliente(text[]),
  public.msg_prenotato_escludi(text[], boolean), public.msg_prenotato_segnala(text[], boolean, date, text, boolean) from public, anon;
grant execute on function public.msg_prenotato_gestione(text[], text, text, text, text[]), public.msg_prenotato_avviso(text[], integer, integer),
  public.msg_prenotato_esclusi_elenco(text[], text, text[]), public.msg_prenotato_per_cliente(text[]),
  public.msg_prenotato_escludi(text[], boolean), public.msg_prenotato_segnala(text[], boolean, date, text, boolean) to authenticated;

-- Primo riempimento e aggiornamento dopo il giro del mattino (se non c'è un giro nuovo non fa nulla)
select public._msg_prenotato_mancanti_aggiorna();
select cron.schedule('prenotato-mancanti', '*/20 3-8 * * *', 'select public._msg_prenotato_mancanti_aggiorna()');
