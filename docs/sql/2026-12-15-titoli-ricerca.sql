-- 15/12/2026 - Ricerca di una parola nei titoli insieme a un filtro sui clienti: "Calcolo troppo pesante".
--
-- La pagina cerca nella tabella msg_titoli (53.000 righe) e la regola di accesso richiamava _is_admin_pde() su ogni
-- riga: oltre 8 secondi, quindi timeout. Con (select ...) il controllo si fa una volta sola. Chi può leggere non cambia.
-- Da lanciare nell'editor SQL di Supabase: è immediata, si può fare anche di giorno.

alter policy msg_titoli_select on public.msg_titoli using ((select public._is_admin_pde()));
