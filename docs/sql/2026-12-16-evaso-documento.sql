-- 16/12/2026 - Evaso del giorno per data del documento Messaggerie, senza conto estimatorio (Avanzamento giornata).
--
-- I dati li raccoglie la edge function evaso-memoria (job evaso-memoria, tabelle msg_evaso_righe, msg_evaso_mov e
-- msg_evaso_giro, già nel database): copie evase riga per riga con numero e data del documento, gli stessi del file PPSVMAGG.
-- Prove sui giorni chiusi (clienti noti, editori dell'app, lordo):
--   15/12: 837.416 euro contro 833.745 del file (+0,4%); 21.272 righe su 23.563 identiche al file;
--   14/12: 499.480 + 227.993 di fatture del conto estimatorio contro 726.672 (+0,1%).
-- Conto estimatorio (tipo documento YCE*, Ubik e Mondadori): la merce parte ma nel file entra solo con la fattura, una volta
-- al mese e tutta insieme. Qui è fuori dall'evaso e contata a parte. La fattura si conosce solo con il file.
-- Solo funzioni di lettura, nessuna tabella modificata. Da lanciare nell'editor SQL di Supabase. Leggero.

-- Copie evase tra due giorni compresi (solo per le funzioni qui sotto). Documento non ancora scritto: vale il giorno di lettura.
-- Fuori i clienti che non sono nei file Messaggerie e gli editori non ancora in carico, come _msg_evasioni_righe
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
    and exists (select 1 from public.msg_clienti c where c.codice_cliente = q.cli)
    and not exists (select 1 from public.msg_editori_ingresso i
                    where i.codice_editore in (r.editore_cod, ltrim(r.editore_cod, '0')) and i.dal > q.giorno)
$$;
revoke all on function public._msg_evaso_doc(date, date, text[], text[]) from public, anon, authenticated;

-- Pagina: evaso per giorno, con il conto estimatorio a parte (ce_*)
create or replace function public.msg_evaso_totali(p_dal date, p_al date, p_codici text[] default null, p_clienti text[] default null)
returns table(data date, righe bigint, copie numeric, valore numeric, ce_righe bigint, ce_copie numeric, ce_valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select e.giorno, count(*) filter (where not e.estimatorio)::bigint,
           coalesce(sum(e.copie) filter (where not e.estimatorio), 0), coalesce(sum(e.valore) filter (where not e.estimatorio), 0),
           count(*) filter (where e.estimatorio)::bigint,
           coalesce(sum(e.copie) filter (where e.estimatorio), 0), coalesce(sum(e.valore) filter (where e.estimatorio), 0)
    from public._msg_evaso_doc(p_dal, p_al, p_codici, p_clienti) e
    group by e.giorno order by e.giorno;
end $$;
revoke all on function public.msg_evaso_totali(date, date, text[], text[]) from public, anon;
grant execute on function public.msg_evaso_totali(date, date, text[], text[]) to authenticated;

-- Pagina: evaso di un giorno per editore, canale, gruppo, cliente o ora di lettura, senza conto estimatorio
create or replace function public.msg_evaso_giorno(p_data date, p_livello text default 'editore', p_codici text[] default null, p_clienti text[] default null)
returns table(chiave text, nome text, dettaglio text, righe bigint, clienti bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    with r as (
      select e.*, coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public._msg_evaso_doc(p_data, p_data, p_codici, p_clienti) e
      left join public.msg_clienti_gruppo g on g.codice_cliente = e.cli
      where not e.estimatorio
    ), k as (
      select r.*, case p_livello when 'cliente' then r.cli when 'gruppo' then r.gruppo when 'canale' then r.canale
                                 when 'ora' then r.ora else r.editore_cod end k
      from r
    )
    select k.k,
           case p_livello when 'cliente' then coalesce(max(k.ragione_sociale), 'Cliente ' || k.k)
                          when 'editore' then coalesce(max(k.editore_des), k.k) else k.k end,
           case p_livello when 'cliente' then concat_ws(' · ', max(k.citta), max(k.gruppo), max(k.canale)) when 'gruppo' then max(k.canale) else null end,
           count(*)::bigint, count(distinct k.cli)::bigint, sum(k.copie), sum(k.valore)
    from k group by k.k
    order by case when p_livello = 'ora' then 0 else 1 end, case when p_livello = 'ora' then k.k end, 7 desc
    limit 2000;
end $$;
revoke all on function public.msg_evaso_giorno(date, text, text[], text[]) from public, anon;
grant execute on function public.msg_evaso_giorno(date, text, text[], text[]) to authenticated;

-- Pagina: ultimo giro del robot evaso-memoria
create or replace function public.msg_evaso_stato()
returns table(inizio timestamptz, fine timestamptz, errore text, ultimo_finito timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select g.inizio, g.fine, g.errore, (select max(f.fine) from public.msg_evaso_giro f where f.errore is distinct from 'interrotto')
    from public.msg_evaso_giro g order by g.id desc limit 1;
end $$;
revoke all on function public.msg_evaso_stato() from public, anon;
grant execute on function public.msg_evaso_stato() to authenticated;

notify pgrst, 'reload schema';
