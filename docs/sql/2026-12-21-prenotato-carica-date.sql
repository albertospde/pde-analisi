-- 21/12/2026 - Titoli a giacenza zero (foglio Avanzamento evasioni): date di arrivo ed esclusioni caricate da Excel,
-- titoli non arrivati alla data prevista sempre nell'avviso, elenco completo (non più solo i primi 1000).
-- Da lanciare nell'editor SQL di Supabase, anche di giorno: solo funzioni, nessuna tabella nuova.
-- Prima: docs/sql/2026-12-15-prenotato-mancanti.sql.

-- Caricamento dall'Excel. p_righe = [{ean, arrivo, escluso, nota}]: un campo assente o null non cambia nulla.
-- p_prova = true: non scrive, dice solo cosa cambierebbe. p_codici: editori ammessi (null = tutti).
-- Una data di arrivo nuova vale come segnalazione all'editore; una data nuova già passata si rifiuta.
-- Risposta: una riga per EAN con esito ('ok', 'uguale', 'non_trovato', 'altro_editore') e cosa cambia
create or replace function public.msg_prenotato_carica(p_righe jsonb, p_codici text[] default null, p_prova boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare chi text := auth.jwt() ->> 'email'; oggi date := (now() at time zone 'Europe/Rome')::date; v jsonb;
begin
  if not coalesce(_is_admin_pde(), false) then raise exception 'non autorizzato'; end if;
  if jsonb_array_length(p_righe) > 10000 then raise exception 'troppe righe: massimo 10000'; end if;
  perform _msg_prenotato_mancanti_aggiorna();
  with r as (
    select distinct on (x.ean) x.ean, x.arrivo, x.escluso, nullif(left(trim(x.nota), 300), '') nota
    from jsonb_to_recordset(p_righe) as x(ean text, arrivo date, escluso boolean, nota text) where x.ean <> '' order by x.ean, x.arrivo nulls last
  ), k as (
    select r.*, coalesce(t.titolo, n.titolo) titolo,
      m.ean is null and x.ean is null ignoto, p_codici is not null and not coalesce(t.editore_cod = any(p_codici), false) altro,
      m.ean is not null and r.arrivo is not null and (s.segnalato_il is null or r.arrivo is distinct from s.arrivo) data_nuova,
      m.ean is not null and r.nota is not null and r.nota is distinct from s.nota nota_nuova,
      r.escluso is not null and r.escluso <> (x.ean is not null) escluso_nuovo
    from r left join msg_prenotato_mancanti m on m.ean = r.ean left join msg_prenotato_esclusi x on x.ean = r.ean
      left join msg_prenotato_segnalazioni s on s.ean = m.ean and s.aperto = m.aperto
      left join msg_prenotato_titoli t on t.ean = r.ean and t.data = (select max(i.data) from msg_impegnato_stato i where i.fase = 'fatto')
      left join msg_titoli n on n.ean = r.ean
  ), e as (
    select k.*, data_nuova and arrivo >= oggi cambia_data, data_nuova and arrivo < oggi data_passata from k
  )
  select coalesce(jsonb_agg(jsonb_build_object('ean', ean, 'titolo', titolo, 'arrivo', arrivo, 'escluso', escluso, 'nota', nota,
    'esito', case when ignoto then 'non_trovato' when altro then 'altro_editore' when cambia_data or nota_nuova or escluso_nuovo then 'ok' else 'uguale' end,
    'data', coalesce(cambia_data, false), 'nota_nuova', nota_nuova, 'escludi', escluso_nuovo,
    'passata', coalesce(data_passata, false) and not ignoto and not altro) order by ean), '[]'::jsonb)
  into v from e;
  if p_prova then return v; end if;

  -- Segnalazione di un caso precedente dello stesso titolo: si ricomincia da zero
  delete from msg_prenotato_segnalazioni s using msg_prenotato_mancanti m, jsonb_array_elements(v) j
    where s.ean = m.ean and s.aperto <> m.aperto and m.ean = j ->> 'ean' and j ->> 'esito' = 'ok';
  insert into msg_prenotato_segnalazioni as s (ean, aperto, segnalato_il, segnalato_da, arrivo, nota, aggiornato_da)
    select m.ean, m.aperto, case when (j ->> 'data')::boolean then now() end, case when (j ->> 'data')::boolean then chi end,
      case when (j ->> 'data')::boolean then (j ->> 'arrivo')::date end, case when (j ->> 'nota_nuova')::boolean then j ->> 'nota' end, chi
    from jsonb_array_elements(v) j join msg_prenotato_mancanti m on m.ean = j ->> 'ean'
    where j ->> 'esito' = 'ok' and ((j ->> 'data')::boolean or (j ->> 'nota_nuova')::boolean)
  on conflict (ean) do update set
    segnalato_il = coalesce(excluded.segnalato_il, s.segnalato_il), segnalato_da = coalesce(excluded.segnalato_da, s.segnalato_da),
    arrivo = coalesce(excluded.arrivo, s.arrivo), nota = coalesce(excluded.nota, s.nota), aggiornato_il = now(), aggiornato_da = chi;
  insert into msg_prenotato_esclusi (ean, creato_da)
    select j ->> 'ean', chi from jsonb_array_elements(v) j where j ->> 'esito' = 'ok' and (j ->> 'escludi')::boolean and (j ->> 'escluso')::boolean
    on conflict (ean) do nothing;
  delete from msg_prenotato_esclusi x using jsonb_array_elements(v) j
    where x.ean = j ->> 'ean' and j ->> 'esito' = 'ok' and (j ->> 'escludi')::boolean and not (j ->> 'escluso')::boolean;
  return v;
end $$;
revoke all on function public.msg_prenotato_carica(jsonb, text[], boolean) from public, anon;
grant execute on function public.msg_prenotato_carica(jsonb, text[], boolean) to authenticated;

-- Avviso: come prima, più i titoli segnalati con la data di arrivo passata anche se sotto la soglia di giorni e copie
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
    where q.valida or (q.segnalato_il is not null and q.arrivo is not null) or (q.copie >= p_copie and oggi - q.dal >= p_giorni));
end $$;

-- Elenco dei titoli di uno stato: tetto da 1000 a 10000. Con i primi 1000 per copie, una volta segnalati quelli,
-- i titoli nuovi con poche copie non si sarebbero visti
create or replace function public.msg_prenotato_titoli_elenco(p_codici text[] default null, p_sv text default '1', p_re text default '1',
  p_limite integer default 300, p_ean text default null, p_clienti text[] default null)
returns table(ean text, titolo text, autore text, editore_des text, data_pubblicazione date, copie numeric, valore numeric, righe integer, clienti integer, primo_ordine date)
language plpgsql stable security definer set search_path to 'public' as $$
#variable_conflict use_column
declare d date; dr date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  if p_clienti is null then
    return query
      select t.ean, t.titolo, t.autore, t.editore_des, t.data_pubblicazione, t.copie_prenotato, t.valore_prenotato, t.righe, t.clienti, t.primo_ordine
      from public.msg_prenotato_titoli t
      where t.data = d and (p_codici is null or t.editore_cod = any(p_codici)) and (p_ean is null or t.ean = p_ean)
        and coalesce(t.stato_vendita_cod, '') = coalesce(p_sv, '') and coalesce(t.risposta_editore_cod, '') = coalesce(p_re, '')
      order by t.copie_prenotato desc, t.valore_prenotato desc
      limit least(greatest(p_limite, 1), 10000);
  else
    dr := public._msg_impegnato_giorno_righe();
    if dr is null then return; end if;
    -- Copie, valore e clienti dei soli clienti scelti; righe = righe del dettaglio (sommate per stato e cliente);
    -- primo ordine resta quello del titolo
    return query
      with p as (
        select r.ean, sum(r.copie) copie, sum(r.valore) valore, count(*)::integer righe,
               count(distinct public._msg_impegnato_cli(r.cliente))::integer clienti
        from public.msg_impegnato_righe r
        where r.data = dr and r.fase = 'pren' and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
          and public._msg_impegnato_cli(r.cliente) = any(p_clienti)
        group by r.ean
      )
      select p.ean, t.titolo, t.autore, t.editore_des, t.data_pubblicazione, p.copie, p.valore, p.righe, p.clienti, t.primo_ordine
      from p left join public.msg_prenotato_titoli t on t.data = d and t.ean = p.ean
      where coalesce(t.stato_vendita_cod, '') = coalesce(p_sv, '') and coalesce(t.risposta_editore_cod, '') = coalesce(p_re, '')
      order by p.copie desc, p.valore desc
      limit least(greatest(p_limite, 1), 10000);
  end if;
end $$;

create or replace function public.msg_prenotato_gestione(p_codici text[] default null, p_sv text default '1', p_re text default '1',
  p_ean text default null, p_clienti text[] default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not _is_admin_pde() then return null; end if;
  return (select coalesce(jsonb_agg(to_jsonb(q) order by q.escluso, q.copie desc, q.valore desc), '[]'::jsonb) from (
    select e.*, t.editore_cod, n.editore, coalesce(x.ean is not null, false) escluso,
      greatest(coalesce(c.dal, e.primo_ordine), e.data_pubblicazione) dal, c.segnalato_il, c.segnalato_da, c.arrivo, c.nota, coalesce(c.valida, false) valida
    from msg_prenotato_titoli_elenco(p_codici, p_sv, p_re, 10000, p_ean, p_clienti) e
    left join msg_prenotato_titoli t on t.ean = e.ean and t.data = (select max(s.data) from msg_impegnato_stato s where s.fase = 'fatto')
    left join msg_titoli n on n.ean = e.ean left join _msg_prenotato_casi() c on c.ean = e.ean left join msg_prenotato_esclusi x on x.ean = e.ean) q);
end $$;
