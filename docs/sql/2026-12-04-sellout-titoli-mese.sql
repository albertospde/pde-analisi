-- 2026-12-04 · Sellout per titolo veloce anche su un anno: riepilogo mensile per EAN.
--
-- ed_sellout_titoli (colonna Sellout della Classifica titoli di Publisher Edition) su un editore grande da inizio anno
-- leggeva ~150.000 righe sparse di msg_sellout_giorno (3,5-8 s): andava in timeout. Ora:
--   msg_sellout_titolo_mese(ean, mese, copie): i mesi interi del periodo si leggono da qui (poche righe per titolo),
--   solo i giorni ai bordi (mesi non interi) da msg_sellout_giorno, per data.
-- _msg_sellout_riepiloga aggiorna anche questa tabella (mesi dei giorni caricati dal robot; tutto con null).
-- Si riempie stanotte con il job msg-sellout-riepilogo-storico già in calendario (23:20 UTC del 4/12).
-- Finché è vuota ed_sellout_titoli usa il calcolo di prima.

create table if not exists public.msg_sellout_titolo_mese (
  ean text not null,
  mese date not null,
  copie integer not null,
  primary key (ean, mese)
);
alter table public.msg_sellout_titolo_mese enable row level security;
revoke all on public.msg_sellout_titolo_mese from anon, authenticated;

create or replace function public._msg_sellout_riepiloga(p_giorni date[] default null)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer; v_mesi date[];
begin
  -- 1. per giorno ed editore
  if p_giorni is null then
    truncate public.msg_sellout_editore_giorno;
  else
    delete from public.msg_sellout_editore_giorno where data = any(p_giorni);
  end if;
  insert into public.msg_sellout_editore_giorno (data, editore, codice_editore, titoli, copie, valore)
  select s.data, coalesce(t.editore, ''), coalesce(t.codice_editore, ''), count(*), sum(s.copie),
    sum(s.copie * coalesce(t.prezzo_copertina, 0))
  from public.msg_sellout_giorno s
  left join public.msg_titoli t on t.ean = s.ean
  where p_giorni is null or s.data = any(p_giorni)
  group by 1, 2, 3;
  get diagnostics n = row_count;

  -- 2. per titolo e mese (i mesi dei giorni toccati, interi)
  if p_giorni is null then
    truncate public.msg_sellout_titolo_mese;
    insert into public.msg_sellout_titolo_mese (ean, mese, copie)
    select ean, date_trunc('month', data)::date, sum(copie) from public.msg_sellout_giorno group by 1, 2;
  else
    v_mesi := array(select distinct date_trunc('month', g)::date from unnest(p_giorni) g);
    delete from public.msg_sellout_titolo_mese where mese = any(v_mesi);
    insert into public.msg_sellout_titolo_mese (ean, mese, copie)
    select s.ean, date_trunc('month', s.data)::date, sum(s.copie)
    from public.msg_sellout_giorno s, unnest(v_mesi) m
    where s.data >= m and s.data < (m + interval '1 month')::date
    group by 1, 2;
  end if;
  return n;
end $function$;
revoke all on function public._msg_sellout_riepiloga(date[]) from public, anon, authenticated;

-- Copie di sellout per EAN di un codice editore in [p_a, p_b]: mesi interi dal riepilogo mensile, bordi dal giornaliero
create or replace function public._msg_sellout_titoli_editore(v text, p_a date, p_b date)
returns table (ean text, copie bigint)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare m1 date; m2 date;   -- primo giorno del primo mese intero, primo giorno dopo l'ultimo mese intero
begin
  m1 := case when p_a = date_trunc('month', p_a)::date then p_a else (date_trunc('month', p_a) + interval '1 month')::date end;
  m2 := case when p_b = ((date_trunc('month', p_b) + interval '1 month')::date - 1) then p_b + 1 else date_trunc('month', p_b)::date end;
  if m1 >= m2 then m1 := p_b + 1; m2 := p_b + 1; end if;   -- nessun mese intero: tutto dal giornaliero
  -- i giorni ai bordi si prendono prima per data (pochi giorni, indice BRIN) e poi si filtrano per editore:
  -- partire dai titoli dell'editore leggerebbe tutta la storia di ogni EAN
  return query
  with g as materialized (
    select s.ean, s.copie from public.msg_sellout_giorno s
    where (s.data >= p_a and s.data < least(m1, p_b + 1)) or (s.data >= greatest(m2, p_a) and s.data <= p_b))
  select x.ean, sum(x.copie)::bigint from (
    select tm.ean, tm.copie from public.msg_sellout_titolo_mese tm join public.msg_titoli t on t.ean = tm.ean
    where t.codice_editore = v and tm.mese >= m1 and tm.mese < m2
    union all
    select g.ean, g.copie from g join public.msg_titoli t on t.ean = g.ean where t.codice_editore = v
  ) x group by 1;
end $function$;
revoke all on function public._msg_sellout_titoli_editore(text, date, date) from public, anon, authenticated;

create or replace function public.ed_sellout_titoli(p_editore text, p_dal date, p_al date)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare v text := public._ed_codice(p_editore);
  d1 date := (p_dal - interval '1 year')::date; a1 date := (p_al - interval '1 year')::date;
begin
  if v is null then raise exception 'Accesso non autorizzato'; end if;
  if not exists (select 1 from public.msg_sellout_titolo_mese) then
    -- riepilogo mensile non ancora riempito: calcolo di prima
    return (select coalesce(jsonb_agg(jsonb_build_object('ean', x.ean, 'copie', x.copie, 'copie1', x.copie1)), '[]') from (
      select s.ean,
        coalesce(sum(s.copie) filter (where s.data between p_dal and p_al), 0) copie,
        coalesce(sum(s.copie) filter (where s.data between d1 and a1), 0) copie1
      from public.msg_titoli t
      join public.msg_sellout_giorno s on s.ean = t.ean
      where t.codice_editore = v and (s.data between p_dal and p_al or s.data between d1 and a1)
      group by s.ean) x);
  end if;
  return (with a as materialized (select * from public._msg_sellout_titoli_editore(v, p_dal, p_al)),
               b as materialized (select * from public._msg_sellout_titoli_editore(v, d1, a1))
    select coalesce(jsonb_agg(jsonb_build_object('ean', coalesce(a.ean, b.ean), 'copie', coalesce(a.copie, 0), 'copie1', coalesce(b.copie, 0))), '[]')
    from a full join b on b.ean = a.ean);
end $function$;
