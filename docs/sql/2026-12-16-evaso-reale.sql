-- 16/12/2026 - Evaso reale della giornata (foglio Avanzamento giornata di PDE Analisi).
--
-- Confronto riga per riga (EAN e cliente) tra le righe uscite dalla coda (msg_evasioni_coda) e i file PPSVMAGG del
-- 10, 11, 14 e 15/12: il giorno in cui la riga esce dalla coda è quello del file. Il totale però non tornava perché:
--   1. il portale mette la riga a 5-Spedito prima di scrivere le copie evase: il robot leggeva 0 e la riga restava fuori
--      (il 15/12 4.793 righe, 186.000 euro). Nel file quelle righe ci sono, il 98% con le copie ordinate:
--      finché l'evaso è zero si usano le copie della riga in coda;
--   2. il portale ha clienti che nei file Messaggerie non ci sono (non sono in msg_clienti): si tolgono;
--   3. gli editori non ancora in carico (msg_editori_ingresso) nell'app sono esclusi fino alla data di ingresso: si tolgono.
-- Resta fuori quello che nella coda non compare mai (il 14/12 un rifornimento Mondadori da 208.000 euro).
-- Solo funzioni di lettura, nessuna tabella modificata. Da lanciare nell'editor SQL di Supabase. Leggero.

-- Righe evase tra due giorni compresi, con le copie giuste (solo per le due funzioni qui sotto)
create or replace function public._msg_evasioni_righe(p_dal date, p_al date, p_codici text[], p_clienti text[])
returns table(giorno date, ora text, cli text, editore_cod text, editore_des text, copie numeric, valore numeric, stimata boolean)
language sql stable set search_path = public as $$
  select (c.uscita at time zone 'Europe/Rome')::date, to_char(c.uscita at time zone 'Europe/Rome', 'HH24'),
         public._msg_impegnato_cli(c.cliente), c.editore_cod, c.editore_des, q.copie, round(q.copie * coalesce(c.prezzo, 0), 2), q.stimata
  from public.msg_evasioni_coda c
  cross join lateral (
    select case when coalesce(c.copie_evase, 0) > 0 then c.copie_evase else c.copie end copie, coalesce(c.copie_evase, 0) = 0 stimata
  ) q
  where c.esito = 'spedita' and (c.copie_evase > 0 or c.stato_uscita like '5-%')
    and c.uscita >= (p_dal::timestamp at time zone 'Europe/Rome') and c.uscita < ((p_al + 1)::timestamp at time zone 'Europe/Rome')
    and (p_codici is null or c.editore_cod = any(p_codici))
    and (p_clienti is null or public._msg_impegnato_cli(c.cliente) = any(p_clienti))
    and exists (select 1 from public.msg_clienti m where m.codice_cliente = public._msg_impegnato_cli(c.cliente))
    and not exists (select 1 from public.msg_editori_ingresso i
                    where i.codice_editore in (c.editore_cod, ltrim(c.editore_cod, '0')) and i.dal > (c.uscita at time zone 'Europe/Rome')::date)
$$;
revoke all on function public._msg_evasioni_righe(date, date, text[], text[]) from public, anon, authenticated;

-- Pagina: totale evaso per giorno
create or replace function public.msg_evasioni_totali(p_dal date, p_al date, p_codici text[] default null, p_clienti text[] default null)
returns table(data date, righe bigint, copie numeric, valore numeric, righe_stimate bigint, valore_stimato numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select r.giorno, count(*)::bigint, sum(r.copie), sum(r.valore),
           count(*) filter (where r.stimata)::bigint, coalesce(sum(r.valore) filter (where r.stimata), 0)
    from public._msg_evasioni_righe(p_dal, p_al, p_codici, p_clienti) r
    group by r.giorno order by r.giorno;
end $$;
revoke all on function public.msg_evasioni_totali(date, date, text[], text[]) from public, anon;
grant execute on function public.msg_evasioni_totali(date, date, text[], text[]) to authenticated;

-- Pagina: righe evase in un giorno per editore, canale, gruppo, cliente o ora (stessa firma di prima, righe corrette)
create or replace function public.msg_evasioni_giorno(p_data date, p_livello text default 'editore', p_codici text[] default null, p_clienti text[] default null)
returns table(chiave text, nome text, dettaglio text, righe bigint, clienti bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public._is_admin_pde() then return; end if;
  return query
    with r as (
      select e.*, coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public._msg_evasioni_righe(p_data, p_data, p_codici, p_clienti) e
      left join public.msg_clienti_gruppo g on g.codice_cliente = e.cli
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
revoke all on function public.msg_evasioni_giorno(date, text, text[], text[]) from public, anon;
grant execute on function public.msg_evasioni_giorno(date, text, text[], text[]) to authenticated;

notify pgrst, 'reload schema';
