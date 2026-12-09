-- Avanzamento evasioni: filtri per canale, categoria, gruppo e cliente (10/12/2026).
-- Le cinque funzioni del foglio ricevono anche p_clienti (codici cliente a 8 cifre, come msg_clienti_gruppo;
-- null = tutti). Con p_clienti (o p_ean) si legge il dettaglio salvato ogni mattina da impegnato-sync in
-- msg_impegnato_righe (fase, tipo, editore, stato, EAN, cliente); senza, i riepiloghi di sempre.
-- Il prenotato per stato del titolo con i clienti: copie dal dettaglio (fase 'pren'), stato vendita e risposta
-- editore del titolo da msg_prenotato_titoli.
-- Le vecchie firme si tolgono: con un parametro in più PostgREST vedrebbe due funzioni con lo stesso nome.
-- Da lanciare nell'editor SQL di Supabase. Leggero: tocca solo funzioni.

-- Codice cliente del portafoglio ordini (10 cifre) come in msg_clienti_gruppo (ultime 8)
create or replace function public._msg_impegnato_cli(c text) returns text
language sql immutable as $$
  select case when c ~ '^\d+$' then right(lpad(c, 10, '0'), 8) else c end
$$;

drop function if exists public.msg_impegnato_riepilogo(text[], text);
drop function if exists public.msg_impegnato_stati(text[], text);
drop function if exists public.msg_impegnato_clienti(text, text[], text, text, text);
drop function if exists public.msg_prenotato_stati(text[], text);
drop function if exists public.msg_prenotato_titoli_elenco(text[], text, text, integer, text);

create or replace function public.msg_impegnato_riepilogo(p_codici text[] default null, p_ean text default null, p_clienti text[] default null)
returns table (data date, tipo text, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric,
               valore_prenotato numeric, finito timestamptz, giorni integer)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  if p_ean is null and p_clienti is null then
    select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
    if d is null then return; end if;
    return query
      select d, i.tipo, sum(i.copie_impegnato), sum(i.valore_impegnato), sum(i.copie_prenotato), sum(i.valore_prenotato),
             (select s.finito from public.msg_impegnato_stato s where s.data = d), (select s.giorni from public.msg_impegnato_stato s where s.data = d)
      from public.msg_impegnato i
      where i.data = d and (p_codici is null or i.editore_cod = any(p_codici)) and i.stato_consegna not like '5-%'
      group by i.tipo;
  else
    d := public._msg_impegnato_giorno_righe();
    if d is null then return; end if;
    return query
      select d, r.tipo,
             coalesce(sum(r.copie) filter (where r.fase = 'imp'), 0), coalesce(sum(r.valore) filter (where r.fase = 'imp'), 0),
             coalesce(sum(r.copie) filter (where r.fase = 'pren'), 0), coalesce(sum(r.valore) filter (where r.fase = 'pren'), 0),
             (select s.finito from public.msg_impegnato_stato s where s.data = d), (select s.giorni from public.msg_impegnato_stato s where s.data = d)
      from public.msg_impegnato_righe r
      where r.data = d and (p_ean is null or r.ean = p_ean) and (p_codici is null or r.editore_cod = any(p_codici))
        and (p_clienti is null or public._msg_impegnato_cli(r.cliente) = any(p_clienti)) and r.stato_consegna not like '5-%'
      group by r.tipo;
  end if;
end $$;

create or replace function public.msg_impegnato_stati(p_codici text[] default null, p_ean text default null, p_clienti text[] default null)
returns table (stato_consegna text, tipo text, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  if p_ean is null and p_clienti is null then
    select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
    if d is null then return; end if;
    return query
      select i.stato_consegna, i.tipo, sum(i.copie_impegnato), sum(i.valore_impegnato), sum(i.copie_prenotato), sum(i.valore_prenotato)
      from public.msg_impegnato i
      where i.data = d and (p_codici is null or i.editore_cod = any(p_codici))
      group by 1, 2;
  else
    d := public._msg_impegnato_giorno_righe();
    if d is null then return; end if;
    return query
      select r.stato_consegna, r.tipo,
             coalesce(sum(r.copie) filter (where r.fase = 'imp'), 0), coalesce(sum(r.valore) filter (where r.fase = 'imp'), 0),
             coalesce(sum(r.copie) filter (where r.fase = 'pren'), 0), coalesce(sum(r.valore) filter (where r.fase = 'pren'), 0)
      from public.msg_impegnato_righe r
      where r.data = d and (p_ean is null or r.ean = p_ean) and (p_codici is null or r.editore_cod = any(p_codici))
        and (p_clienti is null or public._msg_impegnato_cli(r.cliente) = any(p_clienti))
      group by 1, 2;
  end if;
end $$;

create or replace function public.msg_impegnato_clienti(p_livello text default 'canale', p_codici text[] default null, p_ean text default null,
  p_canale text default null, p_gruppo text default null, p_clienti text[] default null)
returns table (chiave text, nome text, dettaglio text, clienti bigint, titoli bigint, copie_impegnato numeric, valore_impegnato numeric,
               copie_prenotato numeric, valore_prenotato numeric, data date)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare d date := public._msg_impegnato_giorno_righe();
begin
  if not public._is_admin_pde() then return; end if;
  if d is null then return; end if;
  return query
    with r as (
      select r.fase, r.ean, r.copie, r.valore, public._msg_impegnato_cli(r.cliente) cliente,
             coalesce(nullif(g.canale_gruppo, ''), 'Non classificato') canale, coalesce(nullif(g.gruppo, ''), 'Non classificato') gruppo,
             g.ragione_sociale, g.citta
      from public.msg_impegnato_righe r
      left join public.msg_clienti_gruppo g on g.codice_cliente = public._msg_impegnato_cli(r.cliente)
      where r.data = d and r.stato_consegna not like '5-%'
        and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
        and (p_clienti is null or public._msg_impegnato_cli(r.cliente) = any(p_clienti))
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
end $$;

create or replace function public.msg_prenotato_stati(p_codici text[] default null, p_ean text default null, p_clienti text[] default null)
returns table (stato_vendita_cod text, stato_vendita_des text, risposta_editore_cod text, risposta_editore_des text,
               titoli bigint, copie numeric, valore numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare d date; dr date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  if p_clienti is null then
    return query
      select t.stato_vendita_cod, max(t.stato_vendita_des), t.risposta_editore_cod, max(t.risposta_editore_des),
             count(*)::bigint, sum(t.copie_prenotato), sum(t.valore_prenotato)
      from public.msg_prenotato_titoli t
      where t.data = d and (p_codici is null or t.editore_cod = any(p_codici)) and (p_ean is null or t.ean = p_ean)
      group by t.stato_vendita_cod, t.risposta_editore_cod;
  else
    dr := public._msg_impegnato_giorno_righe();
    if dr is null then return; end if;
    return query
      with p as (
        select r.ean, sum(r.copie) copie, sum(r.valore) valore
        from public.msg_impegnato_righe r
        where r.data = dr and r.fase = 'pren' and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
          and public._msg_impegnato_cli(r.cliente) = any(p_clienti)
        group by r.ean
      )
      select coalesce(t.stato_vendita_cod, ''), max(t.stato_vendita_des), coalesce(t.risposta_editore_cod, ''), max(t.risposta_editore_des),
             count(*)::bigint, sum(p.copie), sum(p.valore)
      from p left join public.msg_prenotato_titoli t on t.data = d and t.ean = p.ean
      group by 1, 3;
  end if;
end $$;

create or replace function public.msg_prenotato_titoli_elenco(p_codici text[] default null, p_sv text default '1', p_re text default '1',
  p_limite integer default 300, p_ean text default null, p_clienti text[] default null)
returns table (ean text, titolo text, autore text, editore_des text, data_pubblicazione date, copie numeric, valore numeric,
               righe integer, clienti integer, primo_ordine date)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare d date; dr date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  if p_clienti is null then
    return query
      select t.ean, t.titolo, t.autore, t.editore_des, t.data_pubblicazione, t.copie_prenotato, t.valore_prenotato, t.righe, t.clienti, t.primo_ordine
      from public.msg_prenotato_titoli t
      where t.data = d and (p_codici is null or t.editore_cod = any(p_codici)) and (p_ean is null or t.ean = p_ean)
        and coalesce(t.stato_vendita_cod, '') = coalesce(p_sv, '') and coalesce(t.risposta_editore_cod, '') = coalesce(p_re, '')
      order by t.copie_prenotato desc, t.valore_prenotato desc
      limit least(greatest(p_limite, 1), 1000);
  else
    dr := public._msg_impegnato_giorno_righe();
    if dr is null then return; end if;
    -- Copie, valore e clienti dei soli clienti scelti; righe = righe del dettaglio (sommate per stato e cliente);
    -- primo ordine resta quello del titolo
    return query
      with p as (
        select r.ean, sum(r.copie) copie, sum(r.valore) valore, count(*)::integer righe,
               count(distinct public._msg_impegnato_cli(r.cliente))::integer clienti
        from public.msg_impegnato_righe r
        where r.data = dr and r.fase = 'pren' and (p_codici is null or r.editore_cod = any(p_codici)) and (p_ean is null or r.ean = p_ean)
          and public._msg_impegnato_cli(r.cliente) = any(p_clienti)
        group by r.ean
      )
      select p.ean, t.titolo, t.autore, t.editore_des, t.data_pubblicazione, p.copie, p.valore, p.righe, p.clienti, t.primo_ordine
      from p left join public.msg_prenotato_titoli t on t.data = d and t.ean = p.ean
      where coalesce(t.stato_vendita_cod, '') = coalesce(p_sv, '') and coalesce(t.risposta_editore_cod, '') = coalesce(p_re, '')
      order by p.copie desc, p.valore desc
      limit least(greatest(p_limite, 1), 1000);
  end if;
end $$;

revoke all on function public.msg_impegnato_riepilogo(text[], text, text[]) from public, anon;
revoke all on function public.msg_impegnato_stati(text[], text, text[]) from public, anon;
revoke all on function public.msg_impegnato_clienti(text, text[], text, text, text, text[]) from public, anon;
revoke all on function public.msg_prenotato_stati(text[], text, text[]) from public, anon;
revoke all on function public.msg_prenotato_titoli_elenco(text[], text, text, integer, text, text[]) from public, anon;
grant execute on function public.msg_impegnato_riepilogo(text[], text, text[]) to authenticated;
grant execute on function public.msg_impegnato_stati(text[], text, text[]) to authenticated;
grant execute on function public.msg_impegnato_clienti(text, text[], text, text, text, text[]) to authenticated;
grant execute on function public.msg_prenotato_stati(text[], text, text[]) to authenticated;
grant execute on function public.msg_prenotato_titoli_elenco(text[], text, text, integer, text, text[]) to authenticated;

notify pgrst, 'reload schema';
