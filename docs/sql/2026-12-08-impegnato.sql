-- 2026-12-08 Impegnato dal portafoglio ordini Messaggerie (già applicato da Claude, migrazioni
-- msg_impegnato e msg_impegnato_rpc_cron). Fonte: edge function impegnato-sync, che ogni mattina presto
-- legge da poc.messaggerielibri.it (utenza condivisa) le righe degli ordini degli ultimi 100 giorni con
-- QTA_IMPEGNATO_CALC > 0 e poi con QTA_PRENOTATO_CALC > 0, e le somma per tipo documento ed editore.
-- Novità = tipi documento con "Novità" (YBA3, YCE2); Rifornimento = tutti gli altri.
-- Valore = copie × PREZZO_ATTUALE (prezzo di copertina). Chiave della chiamata: app_secrets.impegnato_cron.

create table if not exists public.msg_impegnato (
  data date not null,
  tipo text not null,
  tipo_documento text not null,
  editore_cod text not null,
  editore_des text,
  copie_impegnato numeric not null default 0,
  valore_impegnato numeric not null default 0,
  copie_prenotato numeric not null default 0,
  valore_prenotato numeric not null default 0,
  righe_impegnato int not null default 0,
  righe_prenotato int not null default 0,
  primary key (data, tipo_documento, editore_cod)
);
create table if not exists public.msg_impegnato_stato (
  data date primary key,
  fase text not null,              -- imp → pren → fatto
  next_row int not null default 0, -- riga da cui riprendere
  agg jsonb not null default '{}', -- somme parziali durante il giro
  giorni int,
  totali_portale jsonb,            -- riepilogo-totali del portale, per controllo
  errore text,
  iniziato timestamptz,
  finito timestamptz
);
alter table public.msg_impegnato enable row level security;
alter table public.msg_impegnato_stato enable row level security;
create policy msg_impegnato_admin on public.msg_impegnato for select to authenticated using (public._is_admin_pde());
create policy msg_impegnato_stato_admin on public.msg_impegnato_stato for select to authenticated using (public._is_admin_pde());

-- Riepilogo per la pagina: ultima rilevazione chiusa, per tipo, filtrata per codici editore Messaggerie
create or replace function public.msg_impegnato_riepilogo(p_codici text[] default null)
returns table(data date, tipo text, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric, finito timestamptz, giorni int)
language plpgsql stable security definer set search_path to 'public' as $$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  return query
    select d, i.tipo, sum(i.copie_impegnato), sum(i.valore_impegnato), sum(i.copie_prenotato), sum(i.valore_prenotato),
           (select s.finito from public.msg_impegnato_stato s where s.data = d), (select s.giorni from public.msg_impegnato_stato s where s.data = d)
    from public.msg_impegnato i
    where i.data = d and (p_codici is null or i.editore_cod = any(p_codici))
    group by i.tipo;
end $$;

-- Giro del mattino: ogni 3 minuti tra le 3 e le 4:57 UTC (4-6 ora italiana d'inverno) finché il dato è 'fatto';
-- poi la funzione risponde subito senza collegarsi a Messaggerie. Il dato resta fisso per la giornata.
select cron.schedule('impegnato-mattino', '*/3 3-4 * * *', $c$select net.http_post(
      url := 'https://tdflwenlylhctxssatax.supabase.co/functions/v1/impegnato-sync',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', (select value from public.app_secrets where name = 'impegnato_cron')),
      body := '{}'::jsonb,
      timeout_milliseconds := 150000)$c$);
select cron.schedule('impegnato-pulizia', '40 4 * * 0', $c$delete from public.msg_impegnato where data < current_date - 60; delete from public.msg_impegnato_stato where data < current_date - 60$c$);

-- 2026-12-08 (sera) Avanzamento degli ordini: impegnato e prenotato anche per STATUS_CONSEGNA
-- (0-In trasmissione, 1-Inserito, 2-Pianificato, 3-Completo, 4-Pallettizzato, 5-Spedito, 7/8/9 inevasi e misti).
-- Già applicato da Claude (migrazione msg_impegnato_stato_consegna); impegnato-sync v6 salva la colonna.
alter table public.msg_impegnato add column if not exists stato_consegna text not null default '?';
alter table public.msg_impegnato drop constraint if exists msg_impegnato_pkey;
alter table public.msg_impegnato add primary key (data, tipo_documento, editore_cod, stato_consegna);
create or replace function public.msg_impegnato_stati(p_codici text[] default null)
returns table(stato_consegna text, tipo text, copie_impegnato numeric, valore_impegnato numeric, copie_prenotato numeric, valore_prenotato numeric)
language plpgsql stable security definer set search_path to 'public' as $$
#variable_conflict use_column
declare d date;
begin
  if not public._is_admin_pde() then return; end if;
  select max(s.data) into d from public.msg_impegnato_stato s where s.fase = 'fatto';
  if d is null then return; end if;
  return query
    select i.stato_consegna, i.tipo, sum(i.copie_impegnato), sum(i.valore_impegnato), sum(i.copie_prenotato), sum(i.valore_prenotato)
    from public.msg_impegnato i
    where i.data = d and (p_codici is null or i.editore_cod = any(p_codici))
    group by 1, 2;
end $$;

-- 2026-12-08 (sera) Gli ordini 5-Spedito sono già evasi: msg_impegnato_riepilogo li esclude (and stato_consegna not like '5-%'),
-- così i box e la tabella degli stati (0-4, 7, 9) danno lo stesso totale. Già applicato (migrazione msg_impegnato_senza_spedito).

-- 2026-12-08 (sera) Prenotato titolo per titolo: perché le copie aspettano (stato vendita - risposta editore).
-- 0-x = titolo non ancora uscito; 1-1 = in vendita ma senza giacenza: va chiesto il rifornimento all'editore.
-- Già applicato da Claude (migrazione msg_prenotato_titoli); impegnato-sync v7 riempie la tabella.
-- Si tengono 7 giorni di titoli (job impegnato-pulizia, ora giornaliero alle 4:40 UTC).
alter table public.msg_impegnato_stato add column if not exists tit jsonb not null default '{}';
create table if not exists public.msg_prenotato_titoli (
  data date not null, ean text not null, titolo text, autore text, editore_cod text, editore_des text,
  stato_vendita_cod text, stato_vendita_des text, risposta_editore_cod text, risposta_editore_des text,
  data_pubblicazione date, copie_prenotato numeric not null default 0, valore_prenotato numeric not null default 0,
  righe int not null default 0, clienti int not null default 0, primo_ordine date,
  primary key (data, ean)
);
alter table public.msg_prenotato_titoli enable row level security;
create policy msg_prenotato_titoli_admin on public.msg_prenotato_titoli for select to authenticated using (public._is_admin_pde());
-- msg_prenotato_stati(p_codici): per stato vendita + risposta editore titoli, copie, valore.
-- msg_prenotato_titoli_elenco(p_codici, p_sv, p_re, p_limite): i titoli di uno stato dal più prenotato.
-- Testo completo nella migrazione msg_prenotato_titoli.
