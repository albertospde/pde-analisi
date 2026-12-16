-- 2026-12-16 · Storico di un editore preso da Tableau (Contrasto, codice 698, gennaio 2025 - settembre 2026).
--
-- I mensili Messaggerie dello storico non hanno Contrasto: nell'app c'è solo da ottobre 2026 e ogni confronto con
-- l'anno prima lo dà a zero. Il dettaglio (giorno, cliente, EAN, copie, lordo) viene dal foglio Tableau PDEANALISI e lo
-- carica scripts/importa_tableau_editore.py come un file a parte, numero 900000 + codice (900698).
--
-- Quei mesi sono già archiviati in Parquet, quindi la chiusura normale li rifiuta (_msg_ricalcola_riepiloghi li
-- ricostruirebbe da zero). Per i file da 900000 in su _msg_import_chiudi chiama _msg_import_aggiungi, che SOMMA le righe
-- ai riepiloghi senza toccare quello che c'è. Se i titoli del file hanno già dati in quei giorni si ferma: non può
-- contare due volte. Tutto in una transazione: o entra intero o non cambia niente.
--
-- Cose che Tableau non dà:
--   * il netto: stimato con lo sconto medio dell'editore per canale, dai suoi movimenti ancora nel database;
--   * la bolla di lancio: tutto conta come rifornimento;
--   * titolo e cliente non in anagrafica: nome dal prenotato o dall'anagrafica clienti, altrimenti "Titolo <EAN>".
--     Il nome vero arriva da solo con il primo movimento nei file Messaggerie.
--
-- Da lanciare una volta nell'editor SQL, PRIMA dello script. Da solo non cambia nessun dato.

create or replace function public._msg_import_aggiungi(p_file integer)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
set plan_cache_mode to 'force_custom_plan'
as $function$
declare v_date date[]; v_ean text[]; v_cambiati text[]; v_mesi date[]; v_codice text; v_medio numeric; n integer; r public.msg_importazioni;
begin
  if p_file < 900000 then raise exception 'Il file % non è uno storico da aggiungere', p_file; end if;
  v_codice := ltrim((p_file - 900000)::text, '0');
  v_date := array(select distinct data from public.msg_movimenti where file = p_file);
  v_ean := array(select distinct ean from public.msg_movimenti where file = p_file);
  v_mesi := array(select distinct date_trunc('month', d)::date from unnest(v_date) d);
  if cardinality(v_date) = 0 then raise exception 'Il file % non ha movimenti', p_file; end if;

  select count(*) into n from public.msg_titolo_giorno g where g.data = any(v_date) and g.ean = any(v_ean);
  if n > 0 then raise exception 'Il file % ha titoli già presenti in quei giorni (% righe): si conterebbero due volte', p_file, n; end if;

  -- Anagrafiche mancanti
  insert into public.msg_titoli (ean, titolo, codice_editore, prezzo_copertina)
  select m.ean, coalesce((select p.titolo from public.msg_prenotato_titoli p where p.ean = m.ean and coalesce(p.titolo, '') <> '' limit 1), 'Titolo ' || m.ean),
    v_codice, max(round(m.lordo / nullif(m.copie, 0), 2))
  from public.msg_movimenti m where m.file = p_file group by m.ean
  on conflict (ean) do nothing;
  insert into public.msg_clienti (codice_cliente, ragione_sociale)
  select c.codice_cliente, coalesce((select nullif(trim(a.ragione_sociale), '') from public.anagrafiche_clienti a
      where ltrim(a.codice_cliente, '0') = ltrim(c.codice_cliente, '0') limit 1), 'Cliente ' || c.codice_cliente)
  from (select distinct codice_cliente from public.msg_movimenti where file = p_file) c
  on conflict (codice_cliente) do nothing;
  perform public._msg_aggiorna_clienti();

  -- Netto stimato: sconto medio dell'editore per canale, dai movimenti veri (gli altri file)
  create temp table _sconti on commit drop as
    select g.canale, sum(m.netto) / sum(m.lordo) as quota, sum(m.lordo) as lordo
    from public.msg_movimenti m join public.msg_titoli t on t.ean = m.ean
    join public.msg_clienti_gruppo g on g.codice_cliente = m.codice_cliente
    where t.codice_editore = v_codice and m.file < 900000
    group by g.canale having sum(m.lordo) > 0;
  select sum(quota * lordo) / sum(lordo) into v_medio from _sconti;
  if v_medio is null then raise exception 'Nessun movimento dell''editore % da cui ricavare lo sconto', v_codice; end if;
  update public.msg_movimenti m set netto = round(m.lordo * coalesce(
    (select s.quota from public.msg_clienti_gruppo g join _sconti s on s.canale = g.canale where g.codice_cliente = m.codice_cliente), v_medio), 2)
  where m.file = p_file;
  drop table _sconti;

  v_cambiati := public._msg_calcola_editori(v_ean);

  -- Stesse esclusioni degli altri file
  delete from public.msg_esclusi where file = p_file;
  insert into public.msg_esclusi (file, data, ean, codice_cliente, movimento, lancio, copie, netto, lordo)
  select p_file, x.* from public._msg_esclusi_calcola(p_file) x;
  insert into public.msg_esclusi_verifiche (file, verificato_il) values (p_file, now())
  on conflict (file) do update set verificato_il = now();

  create temp table _nuove on commit drop as
    select m.data, m.ean, m.codice_cliente, m.lancio, t.editore, public._msg_tipo(m.lancio, m.data, t.data_uscita) as tipo,
      case when m.movimento = 'F' then m.copie else 0 end as cf, case when m.movimento = 'R' then m.copie else 0 end as cr,
      case when m.movimento = 'F' then m.netto else 0 end as nf, case when m.movimento = 'R' then m.netto else 0 end as nr,
      case when m.movimento = 'F' then m.lordo else 0 end as lf, case when m.movimento = 'R' then m.lordo else 0 end as lr
    from public.msg_movimenti m join public.msg_titoli t on t.ean = m.ean
    where m.file = p_file
      and not exists (select 1 from public.msg_esclusi e where e.file = m.file and e.data = m.data and e.ean = m.ean
                      and e.codice_cliente = m.codice_cliente and e.movimento = m.movimento and e.lancio = m.lancio);

  insert into public.msg_titolo_giorno (data, ean, lancio, copie_f, copie_r, netto_f, netto_r, lordo_f, lordo_r)
  select data, ean, lancio, sum(cf), sum(cr), sum(nf), sum(nr), sum(lf), sum(lr) from _nuove group by 1, 2, 3;

  insert into public.msg_editore_giorno as x (data, editore, titoli, copie_f, copie_r, netto_f, netto_r, lordo_f, lordo_r)
  select data, editore, count(distinct ean), sum(cf), sum(cr), sum(nf), sum(nr), sum(lf), sum(lr) from _nuove group by 1, 2
  on conflict (data, editore) do update set titoli = x.titoli + excluded.titoli,
    copie_f = x.copie_f + excluded.copie_f, copie_r = x.copie_r + excluded.copie_r, netto_f = x.netto_f + excluded.netto_f,
    netto_r = x.netto_r + excluded.netto_r, lordo_f = x.lordo_f + excluded.lordo_f, lordo_r = x.lordo_r + excluded.lordo_r;

  insert into public.msg_cliente_giorno as x (data, codice_cliente, tipo, copie_f, copie_r, netto_f, netto_r, lordo_f, lordo_r)
  select data, codice_cliente, tipo, sum(cf), sum(cr), sum(nf), sum(nr), sum(lf), sum(lr) from _nuove group by 1, 2, 3
  on conflict (data, codice_cliente, tipo) do update set
    copie_f = x.copie_f + excluded.copie_f, copie_r = x.copie_r + excluded.copie_r, netto_f = x.netto_f + excluded.netto_f,
    netto_r = x.netto_r + excluded.netto_r, lordo_f = x.lordo_f + excluded.lordo_f, lordo_r = x.lordo_r + excluded.lordo_r;

  insert into public.msg_titolo_mese as x (mese, ean, tipo, copie_f, copie_r, netto_f, netto_r, lordo_f, lordo_r)
  select date_trunc('month', data)::date, ean, tipo, sum(cf), sum(cr), sum(nf), sum(nr), sum(lf), sum(lr) from _nuove group by 1, 2, 3
  on conflict (mese, ean, tipo) do update set
    copie_f = x.copie_f + excluded.copie_f, copie_r = x.copie_r + excluded.copie_r, netto_f = x.netto_f + excluded.netto_f,
    netto_r = x.netto_r + excluded.netto_r, lordo_f = x.lordo_f + excluded.lordo_f, lordo_r = x.lordo_r + excluded.lordo_r;

  insert into public.msg_cliente_mese as x (mese, codice_cliente, tipo, copie_f, copie_r, netto_f, netto_r, lordo_f, lordo_r)
  select date_trunc('month', data)::date, codice_cliente, tipo, sum(cf), sum(cr), sum(nf), sum(nr), sum(lf), sum(lr) from _nuove group by 1, 2, 3
  on conflict (mese, codice_cliente, tipo) do update set
    copie_f = x.copie_f + excluded.copie_f, copie_r = x.copie_r + excluded.copie_r, netto_f = x.netto_f + excluded.netto_f,
    netto_r = x.netto_r + excluded.netto_r, lordo_f = x.lordo_f + excluded.lordo_f, lordo_r = x.lordo_r + excluded.lordo_r;

  -- Giorni disponibili: qualche giorno può avere solo questo editore
  update public.msg_mesi x set giorni = array(select distinct d from (
      select unnest(x.giorni) as d union select y.data from _nuove y where date_trunc('month', y.data)::date = x.mese) q order by d)
  where x.mese = any(v_mesi);
  drop table _nuove;

  -- Titoli che c'erano già e hanno cambiato editore: si rifanno solo i loro giorni
  perform public._msg_ricalcola_editori_giorno(array(
    select distinct g.data from public.msg_titolo_giorno g where g.ean = any(v_cambiati) and g.data <> all(v_date)));

  -- Totali del file e stato; il Parquet si (ri)fa la mattina dopo, con il netto stimato
  update public.msg_importazioni i set
    righe_caricate = s.righe, copie_fornite = s.cf, copie_rese = s.cr, netto_fornito = s.nf, netto_reso = s.nr,
    data_min = s.dmin, data_max = s.dmax, stato = 'completata', completata_il = now(), parquet_il = null, parquet_percorso = null
  from (
    select count(*) as righe,
      coalesce(sum(copie) filter (where movimento = 'F'), 0) as cf, coalesce(sum(copie) filter (where movimento = 'R'), 0) as cr,
      coalesce(sum(netto) filter (where movimento = 'F'), 0) as nf, coalesce(sum(netto) filter (where movimento = 'R'), 0) as nr,
      min(data) as dmin, max(data) as dmax
    from public.msg_movimenti where file = p_file
  ) s
  where i.file = p_file returning i.* into r;
  return jsonb_build_object('passo', null, 'importazione', to_jsonb(r));
end $function$;

revoke all on function public._msg_import_aggiungi(integer) from public, anon, authenticated;

-- Chiusura: uguale a prima, più la deviazione dei file da 900000 in su
create or replace function public._msg_import_chiudi(p_file integer, p_passo integer)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
set plan_cache_mode to 'force_custom_plan'
as $function$
declare v_date date[]; v_ean text[]; v_cambiati text[]; r public.msg_importazioni;
begin
  if p_file >= 900000 then return public._msg_import_aggiungi(p_file); end if;   -- storico di un editore da Tableau
  v_date := array(select distinct data from public.msg_movimenti where file = p_file);

  if p_passo = 1 then
    perform public._msg_import_togli_giornalieri(p_file);
    update public.msg_importazioni i set
      righe_caricate = s.righe, copie_fornite = s.cf, copie_rese = s.cr, netto_fornito = s.nf, netto_reso = s.nr,
      data_min = s.dmin, data_max = s.dmax
    from (
      select count(*) as righe,
        coalesce(sum(copie) filter (where movimento = 'F'), 0) as cf, coalesce(sum(copie) filter (where movimento = 'R'), 0) as cr,
        coalesce(sum(netto) filter (where movimento = 'F'), 0) as nf, coalesce(sum(netto) filter (where movimento = 'R'), 0) as nr,
        min(data) as dmin, max(data) as dmax
      from public.msg_movimenti where file = p_file
    ) s
    where i.file = p_file;
    perform public._msg_aggiorna_clienti();
    perform public._msg_aggiorna_uscite(p_file);
    return jsonb_build_object('passo', 2);

  elsif p_passo = 2 then
    v_ean := array(select distinct ean from public.msg_movimenti where file = p_file);
    v_cambiati := public._msg_calcola_editori(v_ean);
    perform public._msg_sincronizza_ingressi();
    delete from public.msg_esclusi where file = p_file;
    insert into public.msg_esclusi (file, data, ean, codice_cliente, movimento, lancio, copie, netto, lordo)
    select p_file, x.* from public._msg_esclusi_calcola(p_file) x;
    insert into public.msg_esclusi_verifiche (file, verificato_il) values (p_file, now())
    on conflict (file) do update set verificato_il = now();
    perform public._msg_ricalcola_riepiloghi(v_date, false);
    perform public._msg_ricalcola_editori_giorno(array(
      select distinct g.data from public.msg_titolo_giorno g where g.ean = any(v_cambiati) and g.data <> all(v_date)));
    return jsonb_build_object('passo', 3, 'titoli_cambiati', coalesce(array_length(v_cambiati, 1), 0));

  elsif p_passo = 3 then
    perform public._msg_ricalcola_mesi(v_date);
    update public.msg_importazioni set stato = 'completata', completata_il = now() where file = p_file returning * into r;
    return jsonb_build_object('passo', null, 'importazione', to_jsonb(r));
  end if;
  raise exception 'Passo non valido: %', p_passo;
end $function$;
