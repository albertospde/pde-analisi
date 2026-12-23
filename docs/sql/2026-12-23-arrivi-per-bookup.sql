-- 23/12/2026 - Data prevista di arrivo delle copie in magazzino, letta da BookUp (Consultazione titoli).
-- Da lanciare nell'editor SQL di Supabase, anche di giorno: una funzione di sola lettura, nessuna tabella nuova.
-- Prima: docs/sql/2026-12-15-prenotato-mancanti.sql.
-- Restituisce solo EAN e data (niente note, né chi l'ha inserita), per i titoli ancora senza copie: quando il titolo
-- arriva, la data sparisce da sola. Fuori i titoli esclusi. La leggono gli utenti attivi di agenti_pde.
create or replace function public.msg_arrivi_previsti(p_eans text[])
returns table(ean text, arrivo date) language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not exists (select 1 from _agente_me()) then raise exception 'non autorizzato'; end if;
  if cardinality(p_eans) > 2000 then raise exception 'troppi titoli: massimo 2000'; end if;
  return query select m.ean, s.arrivo from msg_prenotato_mancanti m
    join msg_prenotato_segnalazioni s on s.ean = m.ean and s.aperto = m.aperto
    where m.ean = any(p_eans) and s.segnalato_il is not null and s.arrivo is not null
      and not exists (select 1 from msg_prenotato_esclusi x where x.ean = m.ean);
end $$;
revoke all on function public.msg_arrivi_previsti(text[]) from public, anon;
grant execute on function public.msg_arrivi_previsti(text[]) to authenticated;
