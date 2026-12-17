-- 17/12/2026 - Evaso del giorno: fatture del conto estimatorio a parte, fuori omaggi e resi all'editore, robot più leggero.
--
-- Le fatture del conto estimatorio (Ubik e Mondadori, una volta al mese) nel file PPSVMAGG hanno causale Y29O: quel giorno non
-- parte merce. La pagina le toglie dalla barra del giorno e le scrive a parte. Il fornito degli altri fogli non cambia.
-- Prova del 16/12 (primo giorno intero): scarto sul file -0,03%.
-- Da lanciare per intero nell'editor SQL di Supabase. Non cancella dati. Leggero.

begin;

-- 1. Robot evaso-memoria v3: da che riga partire (salta i documenti con lettere, sempre in cima) e pagine vuote di fila
alter table public.msg_evaso_giro add column if not exists offset_doc int, add column if not exists vuote int not null default 0;

-- 2. Evaso: fuori anche omaggi (YOM), resi all'editore (YRUE) e ordini ai privati (YBP), che nel file non ci sono
create or replace function public._msg_evaso_doc(p_dal date, p_al date, p_codici text[], p_clienti text[])
returns table(giorno date, ora text, cli text, editore_cod text, editore_des text, copie numeric, valore numeric, estimatorio boolean)
language sql stable set search_path = public as $$
  select q.giorno, to_char(m.quando at time zone 'Europe/Rome', 'HH24'), q.cli, r.editore_cod, r.editore_des,
         m.copie, m.valore, coalesce(r.tipo_doc like 'YCE%', false)
  from public.msg_evaso_mov m
  join public.msg_evaso_righe r on r.chiave = m.chiave
  cross join lateral (select coalesce(m.data_doc, (m.quando at time zone 'Europe/Rome')::date) giorno, public._msg_impegnato_cli(r.cliente) cli) q
  where (m.data_doc between p_dal and p_al
         or (m.data_doc is null and m.quando >= (p_dal::timestamp at time zone 'Europe/Rome') and m.quando < ((p_al + 1)::timestamp at time zone 'Europe/Rome')))
    and (p_codici is null or r.editore_cod = any(p_codici))
    and (p_clienti is null or q.cli = any(p_clienti))
    and coalesce(r.tipo_doc, '') not in ('YOM', 'YRUE', 'YBP')
    and exists (select 1 from public.msg_clienti c where c.codice_cliente = q.cli)
    and not exists (select 1 from public.msg_editori_ingresso i
                    where i.codice_editore in (r.editore_cod, ltrim(r.editore_cod, '0')) and i.dal > q.giorno)
$$;
revoke all on function public._msg_evaso_doc(date, date, text[], text[]) from public, anon, authenticated;

-- 3. Fatture del conto estimatorio per giorno, con le stesse esclusioni dei riepiloghi (editori non ancora entrati, clienti esclusi)
create index if not exists msg_bolle_file_estimatorio on public.msg_bolle_file (data) where causale = 'Y29O';
create or replace function public.msg_estimatorio_fatture(p_dal date, p_al date, p_editori text[] default null)
returns table(data date, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select b.data, sum(b.copie)::numeric, sum(b.copie * b.prezzo)
    from public.msg_bolle_file b left join public.msg_titoli t on t.ean = b.ean
    where b.causale = 'Y29O' and b.data between p_dal and p_al
      and (p_editori is null or coalesce(t.editore, '') = any(p_editori))
      and not exists (select 1 from public.msg_editori_ingresso i where i.editore = t.editore and b.data < i.dal)
      and not exists (select 1 from public.msg_esclusioni_cliente x join public.msg_clienti_gruppo c on c.canale = x.canale
                      where x.editore = t.editore and c.codice_cliente = public._msg_impegnato_cli(b.cliente)
                        and (x.dal is null or b.data >= x.dal) and (x.al is null or b.data <= x.al))
    group by b.data order by b.data;
end $$;
revoke all on function public.msg_estimatorio_fatture(date, date, text[]) from public, anon;
grant execute on function public.msg_estimatorio_fatture(date, date, text[]) to authenticated;

-- 4. Ogni mattina, dopo l'importazione, la funzione msg-bolle-file legge le causali del file nuovo (un file per volta). Si tengono 60 giorni
create or replace function public.msg_bolle_avvia()
returns text language plpgsql security definer set search_path = public as $$
declare v record;
begin
  delete from public.msg_bolle_file where data < current_date - 60;
  select i.file, s.percorso_storage into v
    from public.msg_importazioni i join public.sftp_file s on s.nome_remoto = i.nome_file
    where i.stato = 'completata' and i.copie_fornite > 0 and i.data_file >= current_date - 10 and s.scaricato_il > now() - interval '12 days'
      and i.nome_file like 'PPSVMAGG.%' and not exists (select 1 from public.msg_bolle_file b where b.file = i.file)
    order by i.data_file desc limit 1;
  if v.file is null then return 'niente da leggere'; end if;
  perform net.http_post(
    url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/msg-bolle-file',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'impegnato_cron')),
    body := jsonb_build_object('percorso', v.percorso_storage, 'file', v.file), timeout_milliseconds := 140000);
  return 'richiesto il file ' || v.file;
end $$;
revoke all on function public.msg_bolle_avvia() from public, anon, authenticated;
-- Per spegnerlo: select cron.unschedule('msg-bolle-avvia');
select cron.schedule('msg-bolle-avvia', '4-59/10 5-10 * * *', 'select public.msg_bolle_avvia()');

notify pgrst, 'reload schema';
commit;
