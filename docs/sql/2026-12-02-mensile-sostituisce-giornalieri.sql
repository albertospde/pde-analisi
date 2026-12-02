-- 2026-12-02 · Il mensile Messaggerie (PPSVMAFR) sostituisce i giornalieri (PPSVMAGG) dello stesso mese.
--
-- A inizio mese Messaggerie toglie i giornalieri dall'SFTP e pubblica un mensile unico, che è quello corretto
-- (confronto del 2/12: ottobre -15.250 € di fornito, novembre +72.510 €, soprattutto NN e Storia e Letteratura).
-- Il mensile si importa con il numero AAAAMM (scripts/importa_storico.py --solo-movimenti) e resta 'da chiudere'.
-- Alla chiusura notturna (pg_cron msg-import-chiudi), passo 1, si tolgono le importazioni dei giornalieri che
-- cadono tutte dentro quel mese: movimenti, esclusi e riga in msg_importazioni (quindi anche il loro Parquet
-- sparisce dalla pagina). I riepiloghi di quei giorni si rifanno nel passo 2 dai soli movimenti del mensile.
-- Tutto nella stessa transazione della chiusura: se un passo fallisce, i giornalieri tornano al loro posto.
-- Un giornaliero a cavallo di due mesi ferma la chiusura con un messaggio in sftp_esecuzioni: va sistemato a mano.

create or replace function public._msg_import_togli_giornalieri(p_mese integer)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_dal date; v_al date; v_file integer[]; v_nomi text; v_cavallo text;
begin
  if p_mese < 190001 or p_mese > 299912 then return 0; end if;   -- non è un mensile AAAAMM
  v_dal := to_date(p_mese::text, 'YYYYMM');
  v_al := (v_dal + interval '1 month')::date - 1;

  select string_agg(nome_file, ', ') into v_cavallo from public.msg_importazioni
  where file < 100000 and data_min <= v_al and data_max >= v_dal and (data_min < v_dal or data_max > v_al);
  if v_cavallo is not null then
    raise exception 'Giornalieri a cavallo del mese % (%): toglierli a mano prima di chiudere il mensile', p_mese, v_cavallo;
  end if;

  select array_agg(file order by file), string_agg(nome_file, ', ' order by file) into v_file, v_nomi
  from public.msg_importazioni
  where file < 100000 and data_min >= v_dal and data_max <= v_al;
  if v_file is null then return 0; end if;

  delete from public.msg_movimenti where file = any(v_file);
  delete from public.msg_esclusi where file = any(v_file);
  delete from public.msg_esclusi_delta where file = any(v_file);
  delete from public.msg_esclusi_proposti where file = any(v_file);
  delete from public.msg_esclusi_proposte where file = any(v_file);
  delete from public.msg_esclusi_verifiche where file = any(v_file);
  delete from public.msg_importazioni where file = any(v_file);

  insert into public.sftp_esecuzioni (origine, ok, file_scaricati, messaggio)
  values ('importazione', true, 0,
    format('Mensile %s: tolti %s giornalieri dello stesso mese (%s), al loro posto il mensile', p_mese, array_length(v_file, 1), v_nomi));
  return array_length(v_file, 1);
end $function$;

revoke all on function public._msg_import_togli_giornalieri(integer) from public, anon, authenticated;

-- Uguale a prima, con in più la chiamata nel passo 1
create or replace function public._msg_import_chiudi(p_file integer, p_passo integer)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
set plan_cache_mode to 'force_custom_plan'
as $function$
declare v_date date[]; v_ean text[]; v_cambiati text[]; r public.msg_importazioni;
begin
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
