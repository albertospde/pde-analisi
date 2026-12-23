-- 23/12/2026 - Cosa manca in magazzino, giorno per giorno (foglio Avanzamento evasioni): storico del prenotato, titolo per
-- titolo e cliente per cliente, con gli ordini nuovi di ogni giorno.
-- Da lanciare nell'editor SQL di Supabase, anche di giorno (qualche secondo). Prima si lancia, prima parte lo storico:
-- il dettaglio per cliente del portafoglio (msg_impegnato_righe) tiene solo 2 giorni.
-- Prima: docs/sql/2026-12-15-prenotato-mancanti.sql.
--
-- Il giorno è quello della fotografia del mattino presto: le copie "nuove" di un giorno sono gli ordini entrati dopo la
-- fotografia prima. Si salvano solo i cambiamenti, non una copia al giorno: ogni riga vale da "dal" ad "al" compresi
-- (al vuoto = vale ancora). Circa 3.500 righe al giorno invece di 55.000.

-- Giorni fotografati. prec = fotografia prima; prec_cli = fotografia prima con i clienti (null = nuove e uscite non calcolabili)
create table if not exists public.msg_mancanti_foto (
  data date primary key, prec date, con_clienti boolean not null default false, prec_cli date);

-- Titoli. senza_giacenza = in vendita ma senza copie (stato vendita 1 o 2, risposta editore 1)
create table if not exists public.msg_mancanti_titoli (
  ean text not null, dal date not null, al date, senza_giacenza boolean not null, stato text, editore_cod text, editore_des text,
  titolo text, autore text, data_pubblicazione date, primo_ordine date, copie numeric not null, valore numeric not null, clienti integer,
  primary key (ean, dal));
create index if not exists msg_mancanti_titoli_al on public.msg_mancanti_titoli (al);

-- Clienti. prima = copie nella fotografia prima (0 = ordine nuovo, null = primo giorno dello storico);
-- dopo = copie nella fotografia dopo la fine della riga (0 = uscito)
create table if not exists public.msg_mancanti_clienti (
  ean text not null, cliente text not null, dal date not null, al date, copie numeric not null, valore numeric not null,
  prima numeric, dopo numeric, primary key (ean, cliente, dal));
create index if not exists msg_mancanti_clienti_dal on public.msg_mancanti_clienti (dal);
create index if not exists msg_mancanti_clienti_al on public.msg_mancanti_clienti (al);

-- Impegnato (copie assegnate, non ancora spedite) per editore: con il prenotato fa il totale degli ordini aperti del giorno.
-- msg_impegnato tiene solo 60 giorni
create table if not exists public.msg_mancanti_impegnato (
  data date not null, editore_cod text not null, copie numeric not null, valore numeric not null, primary key (data, editore_cod));

alter table public.msg_mancanti_impegnato enable row level security;
alter table public.msg_mancanti_foto enable row level security;
alter table public.msg_mancanti_titoli enable row level security;
alter table public.msg_mancanti_clienti enable row level security;
revoke all on public.msg_mancanti_impegnato, public.msg_mancanti_foto, public.msg_mancanti_titoli, public.msg_mancanti_clienti from anon, authenticated;

-- Aggiunge allo storico le fotografie finite e non ancora lette
create or replace function public._msg_mancanti_aggiorna() returns void
language plpgsql security definer set search_path to 'public' as $$
declare g date; p date; pc date; si boolean;
begin
  for g in select s.data from msg_impegnato_stato s
    where s.fase = 'fatto' and s.data > coalesce((select max(f.data) from msg_mancanti_foto f), '2000-01-01')
      and exists (select 1 from msg_prenotato_titoli t where t.data = s.data) order by 1
  loop
    select max(f.data), max(f.data) filter (where f.con_clienti) into p, pc from msg_mancanti_foto f;

    -- Titoli: si chiude chi è cambiato o non manca più, si apre chi è nuovo o cambiato
    update msg_mancanti_titoli m set al = p
      where m.al is null and not exists (select 1 from msg_prenotato_titoli t where t.data = g and t.ean = m.ean and t.copie_prenotato = m.copie
        and t.valore_prenotato = m.valore and coalesce(t.clienti, 0) = coalesce(m.clienti, 0) and coalesce(t.editore_cod, '') = coalesce(m.editore_cod, '')
        and concat(t.stato_vendita_cod, '-', t.risposta_editore_cod) = m.stato);
    insert into msg_mancanti_titoli (ean, dal, senza_giacenza, stato, editore_cod, editore_des, titolo, autore, data_pubblicazione, primo_ordine, copie, valore, clienti)
      select t.ean, g, coalesce(t.stato_vendita_cod in ('1', '2') and t.risposta_editore_cod = '1', false), concat(t.stato_vendita_cod, '-', t.risposta_editore_cod),
        t.editore_cod, t.editore_des, t.titolo, t.autore, t.data_pubblicazione, t.primo_ordine, t.copie_prenotato, coalesce(t.valore_prenotato, 0), t.clienti
      from msg_prenotato_titoli t where t.data = g and t.copie_prenotato > 0
        and not exists (select 1 from msg_mancanti_titoli m where m.ean = t.ean and m.al is null);

    -- Clienti: solo se il dettaglio del giorno è completo (stesse copie dei titoli, entro l'1%)
    select coalesce(sum(r.copie) >= 0.99 * (select sum(t.copie_prenotato) from msg_prenotato_titoli t where t.data = g), false)
      into si from msg_impegnato_righe r where r.data = g and r.fase = 'pren';
    if si then
      create temp table if not exists tmp_mancanti_cli (ean text, cliente text, copie numeric, valore numeric, primary key (ean, cliente)) on commit drop;
      truncate tmp_mancanti_cli;
      insert into tmp_mancanti_cli select r.ean, coalesce(_msg_impegnato_cli(r.cliente), ''), sum(r.copie), sum(coalesce(r.valore, 0))
        from msg_impegnato_righe r where r.data = g and r.fase = 'pren' and r.ean is not null group by 1, 2 having sum(r.copie) > 0;
      analyze tmp_mancanti_cli;
      update msg_mancanti_clienti m set al = pc, dopo = coalesce((select c.copie from tmp_mancanti_cli c where c.ean = m.ean and c.cliente = m.cliente), 0)
        where m.al is null and not exists (select 1 from tmp_mancanti_cli c where c.ean = m.ean and c.cliente = m.cliente and c.copie = m.copie);
      insert into msg_mancanti_clienti (ean, cliente, dal, copie, valore, prima)
        select c.ean, c.cliente, g, c.copie, c.valore, case when pc is null then null else coalesce(v.copie, 0) end
        from tmp_mancanti_cli c left join msg_mancanti_clienti v on v.ean = c.ean and v.cliente = c.cliente and v.al = pc
        where not exists (select 1 from msg_mancanti_clienti m where m.ean = c.ean and m.cliente = c.cliente and m.al is null);
    end if;
    insert into msg_mancanti_impegnato (data, editore_cod, copie, valore)
      select g, coalesce(i.editore_cod, ''), sum(coalesce(i.copie_impegnato, 0)), sum(coalesce(i.valore_impegnato, 0)) from msg_impegnato i
      where i.data = g and coalesce(i.stato_consegna, '') not like '5-%' group by 2 on conflict do nothing;
    insert into msg_mancanti_foto (data, prec, con_clienti, prec_cli) values (g, p, si, case when si then pc end);
  end loop;
end $$;

-- Un numero per giorno: copie, valore e titoli che mancano, copie nuove e uscite rispetto alla fotografia prima.
-- ordini, ordini_v = tutti gli ordini aperti del giorno (impegnato + tutto il prenotato), per il peso di ciò che manca: null con
-- i filtri EAN e clienti, perché l'impegnato di ogni giorno si conserva solo per editore.
-- p_senza: solo i titoli senza giacenza. I titoli esclusi dal prenotato restano fuori, come nel resto della pagina
create or replace function public.msg_mancanti_giorni(p_dal date, p_al date, p_senza boolean default true, p_codici text[] default null,
  p_ean text default null, p_clienti text[] default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not coalesce(_is_admin_pde(), false) then return null; end if;
  return (
    with g as (select f.* from msg_mancanti_foto f where f.data between p_dal and p_al),
    a as materialized (
      select m.ean, m.dal, coalesce(m.al, 'infinity'::date) fine, m.copie, m.valore, (not p_senza or m.senza_giacenza) ok from msg_mancanti_titoli m
      where m.dal <= p_al and coalesce(m.al, 'infinity'::date) >= (select least(p_dal, min(g.prec), min(g.prec_cli)) from g)
        and (p_codici is null or m.editore_cod = any(p_codici)) and (p_ean is null or m.ean = p_ean)
        and not exists (select 1 from msg_prenotato_esclusi x where x.ean = m.ean)),
    seg as (   -- con il filtro clienti: periodi in cui valgono insieme la riga del cliente e quella del titolo
      select greatest(b.dal, a.dal) dal, least(coalesce(b.al, 'infinity'::date), a.fine) fine, sum(b.copie) copie, sum(b.valore) valore
      from msg_mancanti_clienti b join a on a.ok and a.ean = b.ean and b.dal <= a.fine and coalesce(b.al, 'infinity'::date) >= a.dal
      where p_clienti is not null and b.cliente = any(p_clienti) group by 1, 2),
    tot as (
      select g.data, count(*) filter (where a.ok) titoli, sum(a.copie) filter (where a.ok) copie, sum(a.valore) filter (where a.ok) valore,
          sum(a.copie) pren, sum(a.valore) pren_v from g join a on g.data between a.dal and a.fine
        where p_clienti is null group by 1
      union all
      select g.data, null, sum(s.copie), sum(s.valore), null, null from g join seg s on g.data between s.dal and s.fine where p_clienti is not null group by 1),
    imp as (
      select g.data, coalesce(sum(i.copie), 0) copie, coalesce(sum(i.valore), 0) valore from g join msg_mancanti_impegnato i on i.data = g.data
      where p_clienti is null and p_ean is null and (p_codici is null or i.editore_cod = any(p_codici)) group by 1),
    nuove as (
      select g.data, sum(b.copie - b.prima) copie, sum(b.valore * (b.copie - b.prima) / b.copie) valore, count(distinct b.ean) titoli, count(distinct b.cliente) clienti
      from g join msg_mancanti_clienti b on b.dal = g.data and b.copie > b.prima join a on a.ok and a.ean = b.ean and g.data between a.dal and a.fine
      where p_clienti is null or b.cliente = any(p_clienti) group by 1),
    uscite as (
      select g.data, sum(b.copie - b.dopo) copie, sum(b.valore * (b.copie - b.dopo) / b.copie) valore
      from g join msg_mancanti_clienti b on b.al = g.prec_cli and b.dopo < b.copie join a on a.ok and a.ean = b.ean and g.prec_cli between a.dal and a.fine
      where p_clienti is null or b.cliente = any(p_clienti) group by 1)
    select jsonb_build_object('primo', (select min(f.data) from msg_mancanti_foto f where p_clienti is null or f.con_clienti), 'ultimo', (select max(f.data) from msg_mancanti_foto f),
      'giorni', coalesce((select jsonb_agg(jsonb_build_object('data', g.data, 'prec', g.prec_cli, 'titoli', t.titoli, 'copie', coalesce(t.copie, 0), 'valore', coalesce(t.valore, 0),
          'ordini', i.copie + coalesce(t.pren, 0), 'ordini_v', i.valore + coalesce(t.pren_v, 0),
          'nuove', case when g.prec_cli is not null then coalesce(n.copie, 0) end, 'nuove_v', case when g.prec_cli is not null then coalesce(n.valore, 0) end,
          'nuove_titoli', coalesce(n.titoli, 0), 'nuove_clienti', coalesce(n.clienti, 0),
          'uscite', case when g.prec_cli is not null then coalesce(u.copie, 0) end, 'uscite_v', case when g.prec_cli is not null then coalesce(u.valore, 0) end) order by g.data)
        from g left join tot t on t.data = g.data left join nuove n on n.data = g.data left join uscite u on u.data = g.data left join imp i on i.data = g.data
        where p_clienti is null or g.data >= (select min(f.data) from msg_mancanti_foto f where f.con_clienti)), '[]'::jsonb)));
end $$;

-- I titoli che mancavano in un giorno, con le copie nuove di quel giorno
create or replace function public.msg_mancanti_titoli_giorno(p_data date, p_senza boolean default true, p_codici text[] default null,
  p_ean text default null, p_clienti text[] default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not coalesce(_is_admin_pde(), false) then return null; end if;
  return (
    with a as materialized (
      select m.* from msg_mancanti_titoli m where m.dal <= p_data and (m.al is null or m.al >= p_data) and (not p_senza or m.senza_giacenza)
        and (p_codici is null or m.editore_cod = any(p_codici)) and (p_ean is null or m.ean = p_ean)
        and not exists (select 1 from msg_prenotato_esclusi x where x.ean = m.ean)),
    c as (
      select b.ean, sum(b.copie) copie, sum(b.valore) valore, count(*) clienti,
        sum(b.copie - b.prima) filter (where b.dal = p_data and b.copie > b.prima) nuove, count(*) filter (where b.dal = p_data and b.copie > b.prima) clienti_nuovi
      from msg_mancanti_clienti b join a on a.ean = b.ean
      where b.dal <= p_data and (b.al is null or b.al >= p_data) and (p_clienti is null or b.cliente = any(p_clienti)) group by 1),
    q as (
      select a.ean, a.titolo, a.autore, a.editore_cod, a.editore_des, a.stato, a.data_pubblicazione,
        case when p_clienti is null then a.copie else c.copie end copie, case when p_clienti is null then a.valore else c.valore end valore,
        case when p_clienti is null then a.clienti else c.clienti end clienti, coalesce(c.nuove, 0) nuove, coalesce(c.clienti_nuovi, 0) clienti_nuovi,
        greatest(least(a.primo_ordine, case when s.dal <= p_data then s.dal end), a.data_pubblicazione) manca_dal
      from a left join c on c.ean = a.ean left join msg_prenotato_mancanti s on s.ean = a.ean
      where p_clienti is null or c.ean is not null)
    select coalesce(jsonb_agg(to_jsonb(q) order by q.copie desc, q.valore desc), '[]'::jsonb) from q);
end $$;

-- Chi aspetta: [ean, codice cliente, copie, valore, copie nuove di quel giorno]. p_solo_nuove: solo gli ordini nuovi
create or replace function public.msg_mancanti_clienti_giorno(p_data date, p_senza boolean default true, p_codici text[] default null,
  p_ean text default null, p_clienti text[] default null, p_solo_nuove boolean default true) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not coalesce(_is_admin_pde(), false) then return null; end if;
  if not p_solo_nuove and p_ean is null then raise exception 'per tutti i clienti in attesa serve un titolo'; end if;
  return (
    with q as (
      select b.ean, b.cliente, b.copie, b.valore, case when b.dal = p_data then greatest(b.copie - b.prima, 0) else 0 end nuove
      from msg_mancanti_clienti b join msg_mancanti_titoli m on m.ean = b.ean and m.dal <= p_data and (m.al is null or m.al >= p_data)
      where b.dal <= p_data and (b.al is null or b.al >= p_data) and (not p_solo_nuove or (b.dal = p_data and b.copie > b.prima))
        and (not p_senza or m.senza_giacenza) and (p_codici is null or m.editore_cod = any(p_codici)) and (p_ean is null or b.ean = p_ean)
        and (p_clienti is null or b.cliente = any(p_clienti)) and not exists (select 1 from msg_prenotato_esclusi x where x.ean = b.ean))
    select coalesce(jsonb_agg(jsonb_build_array(q.ean, q.cliente, q.copie, round(q.valore, 2), coalesce(q.nuove, 0)) order by q.nuove desc nulls last, q.copie desc), '[]'::jsonb) from q);
end $$;

revoke all on function public._msg_mancanti_aggiorna() from public, anon, authenticated;
revoke all on function public.msg_mancanti_giorni(date, date, boolean, text[], text, text[]), public.msg_mancanti_titoli_giorno(date, boolean, text[], text, text[]),
  public.msg_mancanti_clienti_giorno(date, boolean, text[], text, text[], boolean) from public, anon;
grant execute on function public.msg_mancanti_giorni(date, date, boolean, text[], text, text[]), public.msg_mancanti_titoli_giorno(date, boolean, text[], text, text[]),
  public.msg_mancanti_clienti_giorno(date, boolean, text[], text, text[], boolean) to authenticated;

-- Primo riempimento (i giorni ancora presenti) e aggiornamento dopo il giro del mattino: senza un giro nuovo non fa nulla
select public._msg_mancanti_aggiorna();
select cron.schedule('mancanti-storico', '10,30,50 3-8 * * *', 'select public._msg_mancanti_aggiorna()');
select f.data, f.con_clienti, (select sum(m.copie) from msg_mancanti_titoli m where m.dal <= f.data and (m.al is null or m.al >= f.data)) copie from public.msg_mancanti_foto f order by 1;
