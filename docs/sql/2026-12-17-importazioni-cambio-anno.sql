-- 2026-12-17 · Importazioni e cambio d'anno. Da lanciare prima della fine di dicembre, anche di giorno (cambia solo tre funzioni).
--
-- 1. Giornaliero a cavallo di due mesi (es. movimenti del 31/12 e del 2/1). Prima fermava la chiusura del mensile;
--    adesso si tolgono dal giornaliero solo i giorni del mese coperto dal mensile e gli altri restano. I totali del file
--    si ricalcolano e il Parquet si rifà con il passaggio del mattino dopo.
-- 2. I numeri dei giornalieri (PPSVMAGG.nnn = giorno dell'anno) ripartono ogni anno. Un file è "già importato" o "già
--    sostituito" solo se è dello stesso anno: si guarda la data del file sul server, con un margine di 6 mesi.
--    Senza questa modifica dal 1/10/2027 i file 274-334 verrebbero saltati senza avviso.
-- 3. msg_import_inizia rifiuta un giornaliero già sostituito dal mensile (il tasto "Importa nel database i nuovi" della
--    pagina lo ricaricherebbe, contandolo due volte) e non sovrascrive i movimenti di un altro anno con lo stesso numero.
--
-- Per tornare indietro: docs/sql/2026-12-03-giornalieri-sostituiti.sql ha la versione precedente delle prime due funzioni
-- (fermarsi prima della parte "una tantum"); per msg_import_inizia basta togliere i due controlli aggiunti.

begin;

-- 1 ─ Il mensile sostituisce i giornalieri, anche quelli a cavallo
create or replace function public._msg_import_togli_giornalieri(p_mese integer)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_dal date; v_al date; v_file integer[]; v_nomi text; v_cavallo integer[]; v_nomi_cavallo text; v_fermi text;
begin
  if p_mese < 190001 or p_mese > 299912 then return 0; end if;   -- non è un mensile AAAAMM
  v_dal := to_date(p_mese::text, 'YYYYMM');
  v_al := (v_dal + interval '1 month')::date - 1;

  -- Giornalieri a cavallo: hanno giorni di questo mese e giorni di un altro
  select array_agg(file order by file), string_agg(nome_file, ', ' order by file),
    string_agg(nome_file, ', ' order by file) filter (where not movimenti_in_db or stato = 'in corso')
  into v_cavallo, v_nomi_cavallo, v_fermi
  from public.msg_importazioni
  where file < 100000 and data_min <= v_al and data_max >= v_dal and (data_min < v_dal or data_max > v_al);
  if v_fermi is not null then
    raise exception 'Giornalieri a cavallo del mese % già archiviati in Parquet o in corso di importazione (%): sistemarli a mano prima di chiudere il mensile', p_mese, v_fermi;
  end if;

  if v_cavallo is not null then
    delete from public.msg_movimenti where file = any(v_cavallo) and data between v_dal and v_al;
    delete from public.msg_esclusi where file = any(v_cavallo) and data between v_dal and v_al;
    -- Le esclusioni proposte erano sul file intero: si tolgono e msg_esclusioni_notte le ricontrolla
    delete from public.msg_esclusi_delta where file = any(v_cavallo);
    delete from public.msg_esclusi_proposti where file = any(v_cavallo);
    delete from public.msg_esclusi_proposte where file = any(v_cavallo);
    delete from public.msg_esclusi_verifiche where file = any(v_cavallo);
    -- Totali e giorni di ciò che resta; parquet_il vuoto = il Parquet si rifà al prossimo passaggio del mattino
    update public.msg_importazioni i set
      righe_caricate = s.righe, copie_fornite = s.cf, copie_rese = s.cr, netto_fornito = s.nf, netto_reso = s.nr,
      data_min = s.dmin, data_max = s.dmax, parquet_il = null, parquet_percorso = null
    from (
      select file, count(*) as righe,
        coalesce(sum(copie) filter (where movimento = 'F'), 0) as cf, coalesce(sum(copie) filter (where movimento = 'R'), 0) as cr,
        coalesce(sum(netto) filter (where movimento = 'F'), 0) as nf, coalesce(sum(netto) filter (where movimento = 'R'), 0) as nr,
        min(data) as dmin, max(data) as dmax
      from public.msg_movimenti where file = any(v_cavallo) group by file
    ) s
    where i.file = s.file;
    -- Nel registro anche loro: reimportarli interi conterebbe due volte i giorni del mensile
    insert into public.msg_giornalieri_sostituiti (file, mese)
    select unnest(v_cavallo), p_mese
    on conflict (file) do update set mese = excluded.mese, tolto_il = now();
    insert into public.sftp_esecuzioni (origine, ok, file_scaricati, messaggio)
    values ('importazione', true, 0,
      format('Mensile %s: dai giornalieri a cavallo (%s) tolti solo i giorni di quel mese, gli altri restano', p_mese, v_nomi_cavallo));
  end if;

  select array_agg(file order by file), string_agg(nome_file, ', ' order by file) into v_file, v_nomi
  from public.msg_importazioni
  where file < 100000 and data_min >= v_dal and data_max <= v_al;
  if v_file is null then return 0; end if;

  -- registro: così msg_import_da_fare non li reimporta più
  insert into public.msg_giornalieri_sostituiti (file, mese)
  select unnest(v_file), p_mese
  on conflict (file) do update set mese = excluded.mese, tolto_il = now();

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

-- 2 ─ File da importare: lo stesso numero di un altro anno è un file nuovo
create or replace function public.msg_import_da_fare()
returns table (id bigint, nome_remoto text, percorso_storage text, file integer)
language sql
stable
security definer
set search_path to 'public'
as $function$
  select distinct on (f.numero) f.id, f.nome_remoto, f.percorso_storage, f.numero
  from (
    select s.id, s.nome_remoto, s.percorso_storage, s.scaricato_il, s.modificato_remoto,
      substring(s.nome_remoto from '(?i)^PPSVMAGG\.?(\d+)$')::int as numero
    from public.sftp_file s
    where s.cancellato_il is null and s.nome_remoto ~* '^PPSVMAGG\.?\d+$'
  ) f
  where not exists (select 1 from public.msg_importazioni i
                    where i.file = f.numero and i.stato in ('completata', 'da chiudere')
                      and f.modificato_remoto < coalesce(i.data_file, i.iniziata_il::date) + interval '6 months')
    and not exists (select 1 from public.msg_giornalieri_sostituiti g
                    where g.file = f.numero
                      and f.modificato_remoto < to_date(g.mese::text, 'YYYYMM') + interval '6 months')
  order by f.numero, f.scaricato_il desc;
$function$;

-- 3 ─ Inizio di un'importazione: due controlli in più, il resto è uguale a prima
create or replace function public.msg_import_inizia(p_file integer, p_nome_file text, p_data_file date, p_righe_file integer)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  if not public._msg_import_autorizzato() then raise exception 'Operazione riservata agli amministratori PDE'; end if;
  if p_file < 100000 then
    if exists (select 1 from public.msg_giornalieri_sostituiti g where g.file = p_file
               and coalesce(p_data_file, current_date) < to_date(g.mese::text, 'YYYYMM') + interval '6 months') then
      raise exception '% è già stato sostituito dal mensile Messaggerie: reimportarlo conterebbe due volte gli stessi giorni', p_nome_file;
    end if;
    if exists (select 1 from public.msg_importazioni i where i.file = p_file and i.righe_caricate > 0
               and coalesce(p_data_file, current_date) >= coalesce(i.data_file, i.iniziata_il::date) + interval '6 months') then
      raise exception '%: nel database c''è ancora il file con lo stesso numero dell''anno prima, non sostituito da un mensile. Va sistemato prima di importare quello nuovo', p_nome_file;
    end if;
  end if;
  delete from public.msg_movimenti where file = p_file;
  insert into public.msg_importazioni (file, nome_file, data_file, righe_file, importata_da)
  values (p_file, p_nome_file, p_data_file, p_righe_file, auth.uid())
  on conflict (file) do update set nome_file = excluded.nome_file, data_file = excluded.data_file,
    righe_file = excluded.righe_file, righe_caricate = null, stato = 'in corso',
    iniziata_il = now(), completata_il = null, importata_da = excluded.importata_da,
    data_min = null, data_max = null, parquet_il = null, movimenti_in_db = true;
end $function$;

commit;

-- Controllo dopo il lancio: deve dare 0 (se non è appena arrivato un file nuovo)
select count(*) as file_da_importare from public.msg_import_da_fare();
