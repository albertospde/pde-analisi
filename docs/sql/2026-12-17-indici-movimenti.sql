-- 2026-12-17 · Ricostruzione notturna dei due indici grandi di msg_movimenti. Si può lanciare di giorno: qui si programma soltanto.
--
-- Il 17/12/2026 la tabella pesa 161 MB e i suoi indici 841 MB: sono rimasti gonfi dopo il caricamento e lo svuotamento dello
-- storico. Quasi tutto sta in due indici: msg_movimenti_cliente_data_idx (439 MB) e msg_movimenti_pkey (323 MB).
--
-- Due job pg_cron, di notte (ora UTC; in Italia un'ora in più): la chiave dalle 0:11, l'altro dalle 0:36, un tentativo ogni
-- 5 minuti. Il job si cancella da solo quando ha finito; se non riesce riprova la notte dopo.
-- Mentre ricostruisce, msg_movimenti è bloccata per pochi minuti. Usa lo stesso blocco di chiusure ed esclusioni, che
-- quindi saltano il turno invece di accodarsi (esclusioni: ogni 3 minuti tra le 0 e le 4 UTC).
-- L'esito, con il peso prima e dopo, è nel registro della vista SFTP Messaggerie (sftp_esecuzioni).
--
-- Per annullare prima che parta:
--   select cron.unschedule('msg-indici-chiave'); select cron.unschedule('msg-indici-cliente');

begin;

create or replace function public._msg_movimenti_ricostruisci_indice(p_indice text, p_job text)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_prima bigint; v_dopo bigint; v_testo text;
begin
  if p_indice not in ('msg_movimenti_pkey', 'msg_movimenti_cliente_data_idx') then raise exception 'Indice non previsto: %', p_indice; end if;
  if not pg_try_advisory_xact_lock(hashtext('msg_import_chiudi_in_attesa')) then return 'chiusura o esclusioni al lavoro: riprovo'; end if;
  if exists (select 1 from public.msg_importazioni where stato in ('in corso', 'da chiudere')) then return 'ci sono file da chiudere: riprovo'; end if;
  v_prima := pg_relation_size(('public.' || p_indice)::regclass);
  execute format('reindex index public.%I', p_indice);
  v_dopo := pg_relation_size(('public.' || p_indice)::regclass);
  v_testo := format('Indice %s ricostruito: da %s a %s', p_indice, pg_size_pretty(v_prima), pg_size_pretty(v_dopo));
  insert into public.sftp_esecuzioni (origine, ok, file_scaricati, messaggio) values ('importazione', true, 0, v_testo);
  perform cron.unschedule(p_job);
  return v_testo;
end $function$;
revoke all on function public._msg_movimenti_ricostruisci_indice(text, text) from public, anon, authenticated;

select cron.schedule('msg-indici-chiave', '11-31/5 0 * * *',
  $$set statement_timeout = '15min'; set lock_timeout = '20s'; select public._msg_movimenti_ricostruisci_indice('msg_movimenti_pkey', 'msg-indici-chiave')$$);
select cron.schedule('msg-indici-cliente', '36-56/5 0 * * *',
  $$set statement_timeout = '15min'; set lock_timeout = '20s'; select public._msg_movimenti_ricostruisci_indice('msg_movimenti_cliente_data_idx', 'msg-indici-cliente')$$);

commit;

-- Controllo, la mattina dopo: i due indici devono essere molto più piccoli e i due job spariti
select c.relname as indice, pg_size_pretty(pg_relation_size(c.oid)) as peso
from pg_index x join pg_class c on c.oid = x.indexrelid
where x.indrelid = 'public.msg_movimenti'::regclass order by pg_relation_size(c.oid) desc;
