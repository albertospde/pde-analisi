-- 2026-12-04 · ed_sellout legge il riepilogo per giorno ed editore (dopo 2026-12-03-sellout-riepilogo.sql).
--
-- Con tutto lo storico caricato (700 giorni, 3,6 milioni di righe) ed_sellout su un editore grande e da inizio anno
-- (periodo + anno prima) leggeva ~150.000 righe sparse: ~3,5 s, e insieme alle altre letture della Panoramica di
-- Publisher Edition superava il timeout di 8 s. Dal riepilogo msg_sellout_editore_giorno è immediata.
-- 'titoli' (titoli distinti con sellout) non si ricava dal riepilogo: non è usato dalle pagine, resta null.
-- Il riepilogo è completo dopo il job della notte (msg-sellout-riepilogo-storico); fino ad allora solo gli ultimi 14 giorni.

create or replace function public.ed_sellout(p_editore text, p_dal date, p_al date)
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
  return (select jsonb_build_object(
      'copie', coalesce(sum(g.copie) filter (where g.data between p_dal and p_al), 0),
      'valore', coalesce(sum(g.valore) filter (where g.data between p_dal and p_al), 0),
      'copie1', coalesce(sum(g.copie) filter (where g.data between d1 and a1), 0),
      'valore1', coalesce(sum(g.valore) filter (where g.data between d1 and a1), 0),
      'titoli', null,
      'dati_dal', (select min(c.data) from public.msg_sellout_caricati c where c.righe > 0),
      'dati_al', (select max(c.data) from public.msg_sellout_caricati c where c.righe > 0))
    from public.msg_sellout_editore_giorno g
    where g.codice_editore = v and (g.data between p_dal and p_al or g.data between d1 and a1));
end $function$;
