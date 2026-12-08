-- 2026-12-08 Rese in lavorazione da Messaggerie "Rese Digital" (la pagina di BookUp → Autorizza rese).
-- Già applicato da Claude (migrazioni msg_rese_lavorazione, msg_rese_rpc, msg_rese_cron).
-- Edge function rese-sync (sorgente in supabase/functions/rese-sync), utenza di Rete RPPSV01, solo lettura.
-- Stati letti (rese create negli ultimi 30 giorni: i job passano giorni=30; senza parametro la funzione usa 365): 3 In approvazione (= da approvare), 4 Approvata, 1 Aperta, 2 Congelata,
-- 6 Accettata. Le lavorate (7) non si leggono: già passate dal magazzino e centinaia di pagine lentissime (rese-sync v5). Per 3 e 4 apre anche il dettaglio della resa per avere copie e valore per editore.
-- Chiave della chiamata: app_secrets.rese_cron.

create table if not exists public.msg_rese (
  numero text primary key,
  rilevato timestamptz not null,
  stato text not null,
  stato_des text,
  cliente_codice text, cliente_nome text, tipo text,
  creazione date, ultimo_cambio date,
  colli numeric, copie_dichiarate numeric, copie_ricevute numeric, titoli numeric, lordo numeric
);
create table if not exists public.msg_rese_editori (
  rilevato timestamptz not null,
  numero text not null,
  editore_cod text not null,
  editore text,
  copie numeric, valore numeric, righe int, copie_autorizzate numeric, copie_non_autorizzate numeric,
  primary key (numero, editore_cod)
);
create table if not exists public.msg_rese_stato (   -- una riga (id 1): avanzamento della rilevazione a pezzi
  -- (+ tentativi int, saltate jsonb: pagine che non rispondono, saltate dopo 3 tentativi)
  id int primary key,
  fase text not null,                                -- elenco → dettaglio → salva → fatto
  stato_idx int, pagina int, coda jsonb, coda_idx int, rese jsonb, editori jsonb,
  iniziato timestamptz, finito timestamptz, n_rese int, errore text
);
alter table public.msg_rese enable row level security;
alter table public.msg_rese_editori enable row level security;
alter table public.msg_rese_stato enable row level security;
create policy msg_rese_admin on public.msg_rese for select to authenticated using (public._is_admin_pde());
create policy msg_rese_editori_admin on public.msg_rese_editori for select to authenticated using (public._is_admin_pde());

-- msg_rese_riepilogo(p_codici): per stato numero rese, copie, valore (lordo dichiarato). Con i codici editore
--   somma le righe per editore (solo stati 3 e 4).
-- msg_rese_elenco(p_codici, p_stato, p_limite): le rese di uno stato ordinate per valore (la pagina mostra le 15
--   più grandi da approvare). Testo completo delle due funzioni: migrazione msg_rese_rpc.

-- Avvio alle 4:30 e ogni ora dalle 8:30 alle 19:30 (ora italiana d'inverno); prosecuzione ogni 3 minuti finché
-- la rilevazione è 'fatto' (da ferma la funzione risponde subito senza collegarsi a Messaggerie).
select cron.schedule('rese-avvio', '30 3,7-18 * * *', $c$select net.http_post(
      url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/rese-sync',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'rese_cron')),
      body := '{"avvia":true,"giorni":30}'::jsonb, timeout_milliseconds := 150000)$c$);
select cron.schedule('rese-prosegui', '1-59/3 * * * *', $c$select net.http_post(
      url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/rese-sync',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'rese_cron')),
      body := '{"giorni":30}'::jsonb, timeout_milliseconds := 150000)$c$);
