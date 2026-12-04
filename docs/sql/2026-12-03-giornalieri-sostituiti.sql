-- 2026-12-03 · I giornalieri sostituiti da un mensile non si reimportano più, e ottobre/novembre 2026 si rimettono a posto.
--
-- Cosa è successo: il 2/12 sera i mensili 202610 e 202611 hanno tolto i giornalieri dei loro mesi
-- (_msg_import_togli_giornalieri cancella anche la riga in msg_importazioni). I file però restano in sftp_file,
-- quindi msg_import_da_fare li ha visti come "da importare" e il workflow importa-ppsvmagg li ha ricaricati
-- (44 giornalieri, PPSVMAGG274-334): ottobre e novembre contano doppio nei riepiloghi.
--
-- 1. msg_giornalieri_sostituiti: registro dei giornalieri tolti perché sostituiti da un mensile.
-- 2. _msg_import_togli_giornalieri li scrive nel registro; msg_import_da_fare li salta.
-- 3. Stanotte (3/12, 20:50 UTC = 21:50) un job pg_cron una tantum rimette i due mensili 'da chiudere':
--    la chiusura notturna (msg-import-chiudi, dalle 21:00 UTC) toglie di nuovo i giornalieri e ricalcola i
--    riepiloghi dei due mesi. Poi il job si cancella da solo.
--    I Parquet dei giornalieri restano nel bucket ma non sono più elencati (msg_parquet_file legge msg_importazioni).

create table if not exists public.msg_giornalieri_sostituiti (
  file integer primary key,
  mese integer not null,
  tolto_il timestamptz not null default now()
);
alter table public.msg_giornalieri_sostituiti enable row level security;
revoke all on public.msg_giornalieri_sostituiti from anon, authenticated;

-- i 44 giornalieri di ottobre e novembre 2026: protetti da subito
insert into public.msg_giornalieri_sostituiti (file, mese)
select file, to_char(data_min, 'YYYYMM')::int
from public.msg_importazioni
where file < 100000 and data_min >= '2026-10-01' and data_max <= '2026-11-30'
on conflict (file) do nothing;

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

create or replace function public.msg_import_da_fare()
returns table (id bigint, nome_remoto text, percorso_storage text, file integer)
language sql
stable
security definer
set search_path to 'public'
as $function$
  select distinct on (substring(f.nome_remoto from '(?i)^PPSVMAGG\.?(\d+)$')::int)
    f.id, f.nome_remoto, f.percorso_storage, substring(f.nome_remoto from '(?i)^PPSVMAGG\.?(\d+)$')::int
  from public.sftp_file f
  where f.cancellato_il is null
    and f.nome_remoto ~* '^PPSVMAGG\.?\d+$'
    and not exists (select 1 from public.msg_importazioni i
                    where i.file = substring(f.nome_remoto from '(?i)^PPSVMAGG\.?(\d+)$')::int and i.stato in ('completata', 'da chiudere'))
    and not exists (select 1 from public.msg_giornalieri_sostituiti s
                    where s.file = substring(f.nome_remoto from '(?i)^PPSVMAGG\.?(\d+)$')::int)
  order by substring(f.nome_remoto from '(?i)^PPSVMAGG\.?(\d+)$')::int, f.scaricato_il desc;
$function$;

-- una tantum: stasera rimette 202610 e 202611 'da chiudere' (la chiusura notturna fa il resto), poi si cancella
create or replace function public._msg_rifai_ott_nov_2026()
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n int;
begin
  update public.msg_importazioni set stato = 'da chiudere', completata_il = null
  where file in (202610, 202611) and stato = 'completata' and movimenti_in_db;
  get diagnostics n = row_count;
  insert into public.sftp_esecuzioni (origine, ok, file_scaricati, messaggio)
  values ('importazione', n = 2, 0,
    format('Ottobre/novembre 2026: %s mensili rimessi da chiudere per togliere di nuovo i giornalieri reimportati', n));
  perform cron.unschedule('msg-rifai-ott-nov-2026');
  return n || ' mensili da chiudere';
end $function$;
revoke all on function public._msg_rifai_ott_nov_2026() from public, anon, authenticated;

select cron.schedule('msg-rifai-ott-nov-2026', '50 20 3 12 *',
  $$set statement_timeout = '1min'; select public._msg_rifai_ott_nov_2026()$$);
