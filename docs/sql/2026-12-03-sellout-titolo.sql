-- 2026-12-03 · Sell-out Arianna + Amazon sul singolo titolo (dopo 2026-12-03-sellout-app.sql).
--
-- 1. msg_sellout_titolo: un EAN giorno per giorno nei giorni scelti, con il prezzo di copertina
--    (PDE Analisi: linea verde nel grafico dell'andamento quando è filtrato un titolo).
-- 2. ed_sellout_titoli: per ogni titolo dell'editore, copie nel periodo e nelle stesse date dell'anno prima
--    (Publisher Edition: colonna nella Classifica titoli di Analisi dati).
-- 3. ed_sellout_titolo: un titolo dell'editore giorno per giorno, periodo e anno prima
--    (Publisher Edition: scheda del titolo che si apre con un clic sulla classifica).
-- Leggono msg_sellout_giorno per chiave (ean, data): veloci anche con l'istanza piccola.

create or replace function public.msg_sellout_titolo(p_ean text, p_date date[])
returns table (data date, copie integer, prezzo numeric)
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
begin
  if not public._is_admin_pde() then return; end if;
  return query
  select s.data, s.copie, t.prezzo_copertina
  from public.msg_sellout_giorno s
  left join public.msg_titoli t on t.ean = s.ean
  where s.ean = p_ean and s.data = any(p_date)
  order by s.data;
end $function$;
revoke all on function public.msg_sellout_titolo(text, date[]) from public, anon;
grant execute on function public.msg_sellout_titolo(text, date[]) to authenticated, service_role;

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
  return (select coalesce(jsonb_agg(jsonb_build_object('ean', x.ean, 'copie', x.copie, 'copie1', x.copie1)), '[]') from (
    select s.ean,
      coalesce(sum(s.copie) filter (where s.data between p_dal and p_al), 0) copie,
      coalesce(sum(s.copie) filter (where s.data between d1 and a1), 0) copie1
    from public.msg_titoli t
    join public.msg_sellout_giorno s on s.ean = t.ean
    where t.codice_editore = v and (s.data between p_dal and p_al or s.data between d1 and a1)
    group by s.ean) x);
end $function$;
revoke all on function public.ed_sellout_titoli(text, date, date) from public, anon;
grant execute on function public.ed_sellout_titoli(text, date, date) to authenticated, service_role;

create or replace function public.ed_sellout_titolo(p_editore text, p_ean text, p_dal date, p_al date)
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
  -- solo titoli dell'editore
  if not exists (select 1 from public.msg_titoli where ean = p_ean and codice_editore = v) then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('data', s.data, 'copie', s.copie, 'prima', s.data < p_dal) order by s.data), '[]')
    from public.msg_sellout_giorno s
    where s.ean = p_ean and (s.data between p_dal and p_al or s.data between d1 and a1));
end $function$;
revoke all on function public.ed_sellout_titolo(text, text, date, date) from public, anon;
grant execute on function public.ed_sellout_titolo(text, text, date, date) to authenticated, service_role;
