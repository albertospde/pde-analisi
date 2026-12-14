-- 14/12/2026 - Esclusioni del sellout per gruppo di clienti, solo in PDE Analisi.
-- Primo uso: togliere il sellout dei codici Amazon (gruppo clienti "Amazon" di msg_clienti_gruppo) per gli editori
-- 58 Mediterranee, 934 Arkeios, 992 Studio Tesi, 995 Amrita, 308 Hermes, su tutto lo storico.
--
-- Il sellout per titolo di Tableau (msg_sellout_giorno) arriva già sommato (Arianna + Amazon) e resta com'è: lo legge
-- anche la Publisher Edition di BookUp (funzioni ed_sellout_*), dove l'esclusione non vale.
-- La parte da togliere si calcola dal sellout per cliente (Parquet sellout_clienti/AAAA-MM.parquet) in
-- scripts/sellout_clienti_parquet.py, ogni sera nel workflow "Tableau e mensili", e si salva in msg_sellout_escluso
-- per giorno ed EAN. Le funzioni msg_sellout_* (solo PDE Analisi) la sottraggono. Cambiando le regole, la sera dopo
-- il robot ricalcola tutti i giorni (versione delle regole diversa).
-- Da lanciare nell'editor SQL di Supabase. Tabelle nuove e funzioni: si può lanciare anche di giorno.

create table if not exists public.msg_sellout_esclusioni (
  id serial primary key,
  codice_editore text not null,
  gruppo_clienti text not null,          -- msg_clienti_gruppo.gruppo
  dal date not null default '2025-01-01',
  al date,                               -- null = senza fine
  nota text
);
alter table public.msg_sellout_esclusioni enable row level security;
revoke all on public.msg_sellout_esclusioni from anon, authenticated;

insert into public.msg_sellout_esclusioni (codice_editore, gruppo_clienti, nota)
select x, 'Amazon', 'Sellout Amazon escluso (richiesta del 14/12/2026)'
from unnest(array['58', '934', '992', '995', '308']) x
where not exists (select 1 from public.msg_sellout_esclusioni e where e.codice_editore = x and e.gruppo_clienti = 'Amazon');

-- Copie da togliere per giorno ed EAN (somma dei clienti esclusi)
create table if not exists public.msg_sellout_escluso (
  data date not null,
  ean text not null,
  codice_editore text not null,
  copie integer not null,
  primary key (data, ean)
);
alter table public.msg_sellout_escluso enable row level security;
revoke all on public.msg_sellout_escluso from anon, authenticated;

-- Giorni già calcolati e con quale versione delle regole
create table if not exists public.msg_sellout_escluso_giorni (
  data date primary key,
  versione text not null,
  calcolato timestamptz not null default now()
);
alter table public.msg_sellout_escluso_giorni enable row level security;
revoke all on public.msg_sellout_escluso_giorni from anon, authenticated;

-- Regole espanse con i codici cliente (8 cifre, come nel Parquet) e la versione
create or replace function public._msg_sellout_esclusioni_regole()
returns table(codice_editore text, clienti text[], dal date, al date)
language sql stable security definer set search_path = public as $$
  select e.codice_editore, array_agg(distinct g.codice_cliente order by g.codice_cliente), min(e.dal), max(e.al)
  from public.msg_sellout_esclusioni e
  join public.msg_clienti_gruppo g on g.gruppo = e.gruppo_clienti
  group by e.codice_editore, e.id
  order by 1;
$$;
revoke all on function public._msg_sellout_esclusioni_regole() from public, anon, authenticated;

-- Per il robot (service role, azione sellout-escluso-piano di msg-import-automatico):
-- regole, EAN degli editori coinvolti, versione e giorni già calcolati
create or replace function public.msg_sellout_escluso_piano()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb; v text;
begin
  select coalesce(jsonb_agg(jsonb_build_object('codice_editore', x.codice_editore, 'clienti', x.clienti, 'dal', x.dal, 'al', x.al)), '[]'::jsonb)
    into r from public._msg_sellout_esclusioni_regole() x;
  v := md5(r::text);
  return jsonb_build_object(
    'versione', v,
    'regole', r,
    'eans', (select coalesce(jsonb_object_agg(t.ean, t.codice_editore), '{}'::jsonb) from public.msg_titoli t
             where t.codice_editore in (select e.codice_editore from public.msg_sellout_esclusioni e)),
    'giorni', (select coalesce(jsonb_agg(g.data order by g.data), '[]'::jsonb) from public.msg_sellout_escluso_giorni g where g.versione = v));
end $$;
revoke all on function public.msg_sellout_escluso_piano() from public, anon, authenticated;

-- Per il robot: sostituisce i giorni dati con le righe nuove [{data, ean, codice_editore, copie}]
create or replace function public.msg_sellout_escluso_carica(p_versione text, p_giorni date[], p_righe jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  delete from public.msg_sellout_escluso where data = any(p_giorni);
  insert into public.msg_sellout_escluso (data, ean, codice_editore, copie)
  select (x->>'data')::date, x->>'ean', x->>'codice_editore', (x->>'copie')::int
  from jsonb_array_elements(coalesce(p_righe, '[]'::jsonb)) x
  where (x->>'data')::date = any(p_giorni) and (x->>'copie')::int <> 0
  on conflict (data, ean) do update set copie = excluded.copie, codice_editore = excluded.codice_editore;
  get diagnostics n = row_count;
  insert into public.msg_sellout_escluso_giorni (data, versione, calcolato)
  select d, p_versione, now() from unnest(p_giorni) d
  on conflict (data) do update set versione = excluded.versione, calcolato = excluded.calcolato;
  return n;
end $$;
revoke all on function public.msg_sellout_escluso_carica(text, date[], jsonb) from public, anon, authenticated;

-- Pagina: regole per il sellout per cliente letto dal Parquet (DuckDB)
create or replace function public.msg_sellout_esclusioni_pagina()
returns table(codice_editore text, clienti text[], dal date, al date)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query select * from public._msg_sellout_esclusioni_regole();
end $$;
revoke all on function public.msg_sellout_esclusioni_pagina() from public, anon;
grant execute on function public.msg_sellout_esclusioni_pagina() to authenticated;

-- Funzioni della pagina: sellout meno la parte esclusa (stesso prezzo di copertina del riepilogo)
create or replace function public.msg_sellout_editori(p_date date[])
returns table(codice_editore text, copie bigint, valore numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query
    with tot as (
      select g.codice_editore, sum(g.copie) copie, sum(g.valore) valore
      from public.msg_sellout_editore_giorno g where g.data = any(p_date) group by 1
    ), esc as (
      select e.codice_editore, sum(e.copie) copie, sum(e.copie * coalesce(t.prezzo_copertina, 0)) valore
      from public.msg_sellout_escluso e left join public.msg_titoli t on t.ean = e.ean
      where e.data = any(p_date) group by 1
    )
    select tot.codice_editore, (tot.copie - coalesce(esc.copie, 0))::bigint, tot.valore - coalesce(esc.valore, 0)
    from tot left join esc using (codice_editore);
end $$;

create or replace function public.msg_sellout_serie(p_date date[], p_editori text[] default null, p_ean text default null)
returns table(data date, copie bigint, valore numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  if p_ean is not null then
    return query select s.data, (s.copie - coalesce(e.copie, 0))::bigint, (s.copie - coalesce(e.copie, 0)) * coalesce(t.prezzo_copertina, 0)
      from public.msg_sellout_giorno s
      left join public.msg_sellout_escluso e on e.data = s.data and e.ean = s.ean
      left join public.msg_titoli t on t.ean = s.ean
      where s.ean = p_ean and s.data = any(p_date) order by 1;
  else
    return query
      with tot as (
        select g.data, sum(g.copie) copie, sum(g.valore) valore
        from public.msg_sellout_editore_giorno g
        where g.data = any(p_date) and (p_editori is null or g.editore = any(p_editori)) group by 1
      ), esc as (
        select e.data, sum(e.copie) copie, sum(e.copie * coalesce(t.prezzo_copertina, 0)) valore
        from public.msg_sellout_escluso e left join public.msg_titoli t on t.ean = e.ean
        where e.data = any(p_date) and (p_editori is null or coalesce(t.editore, '') = any(p_editori))
        group by 1
      )
      select tot.data, (tot.copie - coalesce(esc.copie, 0))::bigint, tot.valore - coalesce(esc.valore, 0)
      from tot left join esc using (data) order by 1;
  end if;
end $$;

create or replace function public.msg_sellout_titoli(p_eans text[], p_date date[])
returns table(ean text, copie bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select s.ean, (sum(s.copie) - coalesce(max(x.copie), 0))::bigint
    from public.msg_sellout_giorno s
    left join (select e.ean, sum(e.copie) copie from public.msg_sellout_escluso e
               where e.ean = any(p_eans) and e.data = any(p_date) group by 1) x on x.ean = s.ean
    where s.ean = any(p_eans) and s.data = any(p_date)
    group by s.ean;
end $$;

create or replace function public.msg_sellout_titolo(p_ean text, p_date date[])
returns table(data date, copie integer, prezzo numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public._is_admin_pde() then return; end if;
  return query
    select s.data, s.copie - coalesce(e.copie, 0), t.prezzo_copertina
    from public.msg_sellout_giorno s
    left join public.msg_sellout_escluso e on e.data = s.data and e.ean = s.ean
    left join public.msg_titoli t on t.ean = s.ean
    where s.ean = p_ean and s.data = any(p_date)
    order by s.data;
end $$;

notify pgrst, 'reload schema';
