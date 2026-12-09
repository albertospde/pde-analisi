-- 2026-12-09 · msg_impegnato_clienti: codice cliente a 10 o a 8 cifre.
--
-- In Tableau il codice destinatario è di 10 cifre ("00" + codice dell'anagrafica a 8 cifre); se il portafoglio
-- ordini lo dà allo stesso modo, lpad(cliente, 8, '0') lo troncherebbe a sinistra e nessun cliente troverebbe
-- canale e gruppo. right(lpad(cliente, 10, '0'), 8) va bene in tutti e due i casi. Leggero: anche di giorno.

create or replace function public.msg_impegnato_clienti(p_livello text default 'canale', p_codici text[] default null, p_ean text default null,
  p_canale text default null, p_gruppo text default null)
returns table (chiave text, nome text, dettaglio text, clienti bigint, titoli bigint, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric, data date)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare d date := public._msg_impegnato_giorno_righe();
begin
  if not public._is_admin_pde() then return; end if;
  if d is null then return; end if;
  return query
    with r as (
      select r.fase, r.ean, r.copie, r.valore, case when r.cliente ~ '^\d+$' then right(lpad(r.cliente, 10, '0'), 8) else r.cliente end cliente,
             coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public.msg_impegnato_righe r
      left join public.msg_clienti_gruppo g on g.codice_cliente = case when r.cliente ~ '^\d+$' then right(lpad(r.cliente, 10, '0'), 8) else r.cliente end
      where r.data = d and r.stato_consegna not like '5-%'
        and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
    ), k as (
      select r.*, case p_livello when 'cliente' then r.cliente when 'gruppo' then r.gruppo else r.canale end k
      from r where (p_canale is null or r.canale = p_canale) and (p_gruppo is null or r.gruppo = p_gruppo)
    )
    select k.k,
           case p_livello when 'cliente' then coalesce(max(k.ragione_sociale), 'Cliente ' || k.k) else k.k end,
           case p_livello when 'cliente' then concat_ws(' · ', max(k.citta), max(k.gruppo), max(k.canale)) when 'gruppo' then max(k.canale) else null end,
           count(distinct k.cliente)::bigint, count(distinct k.ean)::bigint,
           coalesce(sum(k.copie) filter (where k.fase = 'imp'), 0), coalesce(sum(k.valore) filter (where k.fase = 'imp'), 0),
           coalesce(sum(k.copie) filter (where k.fase = 'pren'), 0), coalesce(sum(k.valore) filter (where k.fase = 'pren'), 0),
           d
    from k
    group by k.k
    order by 7 desc
    limit 2000;
end $function$;
revoke all on function public.msg_impegnato_clienti(text, text[], text, text, text) from public, anon;
grant execute on function public.msg_impegnato_clienti(text, text[], text, text, text) to authenticated;
