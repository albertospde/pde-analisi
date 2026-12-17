-- 2026-12-17 · _msg_ricalcola_editori_giorno non si può più chiamare dalle app. Si può lanciare di giorno: cambia solo un permesso.
--
-- La funzione rifà il riepilogo per editore dei giorni indicati e non controlla chi la chiama: qualsiasi utente registrato
-- poteva lanciarla su tutto lo storico e rallentare il database. Non mostrava dati e non poteva falsarli.
-- La usano solo altre funzioni del database (chiusure, esclusioni, msg_editori_settimanale), che girano come postgres:
-- per loro non cambia niente. Nessuna pagina, script o edge function presente sul PC la chiama.

revoke all on function public._msg_ricalcola_editori_giorno(date[]) from public, anon, authenticated;

-- Controllo: deve dare false
select has_function_privilege('authenticated', 'public._msg_ricalcola_editori_giorno(date[])', 'execute') as ancora_aperta;
