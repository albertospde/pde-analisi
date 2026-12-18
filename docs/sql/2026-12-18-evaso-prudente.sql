-- 18/12/2026 - Evaso del giorno mai sopra il file (richiesta di Alberto: "in meno ok, ma non in più"). Già applicato da Claude.
-- 1. Clienti esclusi per editore (msg_esclusioni_cliente, es. Amazon per Amrita e Mediterranee) e editori New Entry anche per nome,
--    come nei riepiloghi dei file. 2. Righe viste la prima volta già con più documenti (evase in parte prima che il robot le seguisse):
--    non si sa quante copie sono dell'ultimo documento, se ne conta una sola. Prova 15-17/12: tra -0,6% e -0,1% sul file.
create or replace function public._msg_evaso_doc(p_dal date, p_al date, p_codici text[], p_clienti text[])
returns table(giorno date, ora text, cli text, editore_cod text, editore_des text, copie numeric, valore numeric, estimatorio boolean)
language sql stable set search_path = public as $$
  select q.giorno, to_char(m.quando at time zone 'Europe/Rome', 'HH24'), q.cli, r.editore_cod, r.editore_des,
         case when m.origine = 'prima, più documenti' then least(m.copie, 1) else m.copie end,
         case when m.origine = 'prima, più documenti' then least(m.valore, coalesce(r.prezzo, 0)) else m.valore end,
         coalesce(r.tipo_doc like 'YCE%', false)
  from public.msg_evaso_mov m
  join public.msg_evaso_righe r on r.chiave = m.chiave
  left join public.msg_titoli t on t.ean = r.ean
  cross join lateral (select coalesce(m.data_doc, (m.quando at time zone 'Europe/Rome')::date) giorno, public._msg_impegnato_cli(r.cliente) cli) q
  where (m.data_doc between p_dal and p_al
         or (m.data_doc is null and m.quando >= (p_dal::timestamp at time zone 'Europe/Rome') and m.quando < ((p_al + 1)::timestamp at time zone 'Europe/Rome')))
    and (p_codici is null or r.editore_cod = any(p_codici))
    and (p_clienti is null or q.cli = any(p_clienti))
    and coalesce(r.tipo_doc, '') not in ('YOM', 'YRUE', 'YBP')
    and exists (select 1 from public.msg_clienti c where c.codice_cliente = q.cli)
    and not exists (select 1 from public.msg_editori_ingresso i
                    where (i.codice_editore in (r.editore_cod, ltrim(r.editore_cod, '0')) or i.editore = t.editore) and i.dal > q.giorno)
    and not exists (select 1 from public.msg_esclusioni_cliente x join public.msg_clienti_gruppo c on c.canale = x.canale
                    where x.editore = t.editore and c.codice_cliente = q.cli
                      and (x.dal is null or q.giorno >= x.dal) and (x.al is null or q.giorno <= x.al))
$$;
revoke all on function public._msg_evaso_doc(date, date, text[], text[]) from public, anon, authenticated;
