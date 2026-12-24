# PDE Analisi

App interna di PDE per analizzare i dati Messaggerie (file PPSVMAGG giornalieri e PPSVMAFR mensili):
fornito, reso e venduto per giorno, editore, titolo, cliente e canale. Rispondere sempre in italiano.

## Struttura

- `index.html`: tutta l'app (HTML, CSS, JS in un file), pubblicata su GitHub Pages (repo albertospde/pde-analisi).
  `UTENTI_AMMESSI` = i tre gestori, vedono tutto. Gli altri si abilitano con la spunta "PDE Analisi" in Gestione utenti del Hub
  (scheda utente o base di categoria; dal 16/12/2026, `abilitatoDalHub` la legge dal kit `pde-accesso.js`): tutti i fogli, senza SFTP e Collane.
  Serve comunque `_is_admin_pde` (Amministratore o Responsabile in `agenti_pde`). Li abilita Alberto, mai da codice.
  Dal 15/12/2026 entrano anche gli 8 account editori (`UTENTI_ACCOUNT`, indirizzo → account): solo Avanzamento evasioni e solo i
  loro editori (limite della pagina, non del database). Stessi indirizzi in `data-solo-per` e in `anche` di
  `PDE HUB/assets/pde-accesso.js`. `?account=CALAVETTA` fa vedere ai gestori la pagina come quell'account.
- Fornito e sellout per canale (dal 18/12/2026, `caricaCanali` / `disegnaCanali`): in fondo al foglio Dati due moduli col totale
  (sopra quest'anno, sotto l'anno prima, stessa scala; dal 18/12 sera non più uno per canale), solo linee. Sopra, gli stessi filtri
  della tabella Clienti (`disegnaFiltriSellout`: livello, voci, ricerca, ✕), che agiscono su tutta la pagina; il clic su una voce resta sullo stesso livello. Con fornito lordo, fatturato (netto) o copie, sellout Arianna + Amazon e sellout / fornito.
  Tutto dai Parquet in DuckDB (`analisiParquet('canali_giorno')`, `soClienti(…, 'canale_data')`, tabella `clienti_canali`): segue
  tutti i filtri; si legge solo quando il riquadro è in vista (IntersectionObserver), per non scaricare i Parquet a chi non scorre.
- Attesa (dal 17/12/2026, oggetto `ATTESA` in `index.html`): pagina ingrigita con i libri che saltellano per ogni lavoro oltre 0,35 s partito da un
  gesto; conta da sola `fetch` e DuckDB. Un lavoro lento che non passa di lì va avvolto in `ATTESA.segui(promessa)`. Ricerche e SFTP: solo etichetta in basso.
- `guida/`: guida all'uso a tendine (`index.html`) e il suo PDF, aperti dalla tendina "Come si usa questo foglio"
  di ogni foglio e dal menu utente. Immagini con nomi e importi di esempio (repo pubblico). Se cambia un foglio, aggiornare anche la guida.
- `scripts/importa-ppsvmagg.mjs`: import automatico dei giornalieri, lanciato dal workflow `.github/workflows/importa-ppsvmagg.yml`.
- `scripts/archivia_parquet.py`: archivia i movimenti in Parquet (bucket `msg-parquet`), passo del workflow del mattino.
- `scripts/importa_storico.py`: import dei mensili dal PC (`--leggi`, `--solo-movimenti`, `--uscite`, `--giornalieri`).
- `scripts/storico_serale.ps1`: un mese di storico per sera, lanciato dall'attività Windows "PDE Analisi - storico serale".
- `docs/tracciato-ppsvmagg.md`: tracciato a lunghezza fissa (813 caratteri) ricostruito a mano.
- `docs/sql/`: registro delle modifiche al database, una per file con data. Le lancia l'utente nell'editor SQL di Supabase.
- Edge function `msg-import-automatico` e `sftp-messaggerie`: sorgente in `GIRO MANAGER/supabase/functions`.
- Impegnato: edge function `impegnato-sync` (sorgente in `supabase/functions/impegnato-sync`) legge ogni mattina presto
  il portafoglio ordini Messaggerie (ultimi 100 giorni, utenza condivisa) e salva in `msg_impegnato`; job pg_cron
  `impegnato-mattino`. La pagina legge `msg_impegnato_riepilogo(p_codici)` e `msg_impegnato_stati(p_codici)` (avanzamento per STATUS_CONSEGNA, spediti esclusi), `msg_prenotato_stati` e `msg_prenotato_titoli_elenco`
  (prenotato titolo per titolo per stato vendita - risposta editore, tabella `msg_prenotato_titoli`, 7 giorni): dato fisso per la giornata. Segue EAN, editori e clienti (canale, categoria, gruppo, cliente: `p_clienti`,
  dal 10/12/2026): con EAN o clienti le funzioni leggono il dettaglio per cliente `msg_impegnato_righe` (2 giorni).
- Filtro PDE / PDE Service (dal 16/12/2026): solo in Avanzamento evasioni (`codiciEvasioni`, `an.f.promo`), si apre su PDE; nella pagina di un
  account su entrambi. PDE Service = `ranking_editori.promozione`, chi non c'è conta come PDE. Gli altri fogli non lo seguono.
- Prenotato, gestione dei titoli (dal 15/12/2026, `docs/sql/2026-12-15-prenotato-mancanti.sql`): `msg_prenotato_esclusi`
  (titoli che l'editore non fornisce: fuori dai totali del prenotato, per tutti; la pagina li sottrae, `msg_impegnato_clienti`
  li salta), `msg_prenotato_mancanti` ("manca dal" = ordine più vecchio in attesa, job `prenotato-mancanti`; se il titolo arriva
  e poi manca di nuovo è un caso nuovo) e `msg_prenotato_segnalazioni` (segnalato all'editore, in arrivo il, nota: vale fino
  alla data di arrivo, senza data 7 giorni). L'avviso per account (`msg_prenotato_avviso`, soglia scelta in pagina, di base
  7 giorni e 10 copie) si ricalcola ogni giorno; solo nell'app, nessuna mail.
  Dal 21/12/2026 (`docs/sql/2026-12-21-prenotato-carica-date.sql`): scaricare l'Excel dei titoli senza giacenza li segna come segnalati
  (`scaricaPren`, con Annulla; non tocca quelli con la data passata). L'Excel compilato (In arrivo il, Escludi, Nota) si ricarica con
  `msg_prenotato_carica` (prima prova, poi conferma; casella vuota = non cambia). Elenchi: nuovi in alto, già segnalati in basso
  (`gruppoPren`). Data di arrivo passata e titolo ancora senza copie: finestra una volta al giorno (`avvisaRitardi`) e riquadro rosso.
  Dal 24/12/2026 il foglio è: riquadri impegnato e prenotato, stati, canali; "Ordini che aspettano le copie" (`caricaPrenotato`, una riga
  per motivo: gli stati con lo stesso significato si sommano); "Titoli senza giacenza" (`caricaAvviso` / `disegnaAvviso`), unico posto per i
  titoli 1-1 e 2-1, con i fogli Da segnalare e Già segnalati e i non arrivati nel riquadro rosso. Legge `msg_prenotato_gestione` con tutti i
  filtri e applica la soglia nella pagina (`msg_prenotato_avviso` non si usa più). Il totale della tabella dei motivi supera il riquadro
  Prenotato delle copie di ordini 5-Spedito in parte: la pagina lo scrive.
  Mail agli editori (`apriMail`, `excelMail`, `creaEml`): con un account, un editore o un EAN scelto (`ambitoMail`), un .eml per editore (bozza di Outlook, `X-Unsent`) con Excel
  da compilare; tutti i titoli senza giacenza o solo oltre la soglia, mai clienti, valori o note interne. Scaricarle segna i titoli come segnalati.
  Nomi corretti solo per le mail in `NOMI_MAIL`, per codice.
  Destinatari (dal 24/12/2026, `docs/sql/2026-12-24-email-editori.sql`): tabella `msg_editori_email` per codice senza zeri (email, cc, uscita),
  letta con `msg_editori_email_leggi(p_codici)` in `destinatariMail`. Gli indirizzi mai nel repo (pubblico): lo SQL con i dati sta in `privato/`,
  esclusa da git. Editori usciti (`uscita` passata, o nessuna riga attiva in `ranking_editori`): in elenco senza spunta. Gli uscenti del
  31/12/2026 li segna in `ranking_editori` il job `editori-uscita-2026-12-31`, che poi si cancella.
  BookUp, Consultazione titoli, mostra la data ("Data prevista arrivo copie in magazzino") con `msg_arrivi_previsti(p_eans)`
  (`docs/sql/2026-12-23-arrivi-per-bookup.sql`): solo EAN e data, solo finché il titolo manca; la vedono tutti gli utenti di BookUp, agenti compresi (scelta di Alberto, 23/12/2026).
- Cosa manca in magazzino, giorno per giorno (dal 23/12/2026, `docs/sql/2026-12-23-mancanti-giornaliero.sql`, `caricaMancanti` / `MANC` in
  `index.html`, foglio Avanzamento evasioni, solo per i tre gestori): storico del prenotato dal 16/12, per cliente dal 22/12 (ordini nuovi dal 23/12). Il job
  `mancanti-storico` (`_msg_mancanti_aggiorna`) dopo il giro del mattino salva solo i cambiamenti, righe valide da `dal` ad `al`:
  `msg_mancanti_titoli`, `msg_mancanti_clienti`, `msg_mancanti_impegnato` (per editore), `msg_mancanti_foto` (giorni letti). Nuove e uscite = differenza
  cliente per cliente con la fotografia prima (dentro anche chi passa da impegnato a prenotato e chi esce dai 100 giorni del portafoglio).
  Peso = mancanti / (impegnato senza spediti + tutto il prenotato): non c'è con i filtri EAN e clienti. Si apre su "Senza giacenza"
  (stato vendita 1 o 2, risposta 1); fuori i titoli esclusi oggi, anche nei giorni passati. Il portafoglio dei giorni prima non si può rileggere.
- Avanzamento giornata (dal 10/12/2026, `docs/sql/2026-12-10-fornito-oggi.sql`): `impegnato-sync` con `{foto: true}`
  fotografa ogni 15 minuti (job pg_cron `portafoglio-foto`, 5-20 UTC) i totali del portafoglio ordini in
  `msg_portafoglio_foto`. Il portale non dà la data di evasione: fornito di oggi = ultima foto − prima foto del giorno
  (righe con `QTA_EVASO` > 0; `VAL_FR_LORDO_DEF_TOT` è il fornito lordo a prezzo di copertina, non il fatturato).
  Solo totale PDE. Reso: ultimo giorno lavorato dai movimenti e rese in magazzino da `msg_rese_titoli_storico`
  (le letture Tableau, anche a mezzogiorno: workflow con `SOLO_TITOLI`). Netto stimato = fornito oggi − reso
  dell'ultimo giorno lavorato. Dal 10/12 la finestra della foto è di un anno (`dal` nella foto: la pagina confronta
  solo foto con la stessa finestra).
- Rese in entrata (fino al 16/12/2026 "Situazione rese"), calcolo nostro (dal 15/12/2026, `docs/sql/2026-12-15-rese-calcolo.sql`; sostituisce la lettura per stati):
  Messaggerie lascia aperte rese già registrate (il cliente spedisce senza il numero assegnato). La pagina legge le rese aperte riga
  per riga (`msg_rese_aperte_dati`), le abbina copia per copia al reso dei Parquet (stesso cliente ed EAN dalla data del DDT) e
  conta "rese in entrata" (fino al 17/12/2026 "da aspettarsi"; in viaggio + in magazzino) tutte le copie non registrate degli ultimi 4 mesi (`RESE_MESI`), come la
  dashboard che guarda l'utente: i conti devono tornare con quella. Niente regola dei 30 giorni, niente rese con DDT più vecchio. Fuori dal totale: già registrate, da autorizzare, in libreria (Tableau, ultimi 4 mesi interi).
  "In viaggio" = senza protocollo di magazzino, "in magazzino" = con protocollo: è una deduzione, Tableau le dà insieme; il
  riquadro dice quanta parte ha il DDT di oltre 30 giorni fa.
  "Perché non è lo stesso numero di Tableau?" (`disegnaReseConti`) riconcilia con il riepilogo della dashboard. Il robot salva il
  totale per ultimo: `msg_rese_tableau` usa l'ultimo giorno con il totale, così una lettura a metà non si vede.
  "Reso previsto" (dal 17/12/2026, `calcolaPrevisto` / `disegnaPrevisto`): media degli ultimi 20 giorni lavorativi × (rapporto del 2025
  tra ±3 giorni intorno alla data e le stesse date) ^ 0,7. Errore sul 2026: 40% sul giorno, 22% su 5 giorni; forchetta = errori degli ultimi
  120 giorni lavorativi. Tutto nella pagina, niente nel database. Il portale rese non anticipa il file: il 17/12 alle 10, 15 e 19:30 nessuna resa lavorata del giorno.
  Grafico "Reso lavorato giorno per giorno" (`disegnaReseGiorni`): reso dei file per data, con l'anno prima; il mese o l'anno si
  sceglie nel riquadro, il foglio non segue il periodo del pannello.
  Posizioni 99-106 delle righe di reso = DDT della libreria: l'importazione automatica lo salva in `msg_reso_ddt` (azione
  `reso-ddt`); per ora serve solo a scrivere "stesso DDT" accanto alla resa. Il DDT spesso cambia: l'abbinamento resta su cliente ed EAN.
- Fornito per data del DDT (dal 10/12/2026 pomeriggio, `docs/sql/2026-12-10-fornito-ddt.sql`): il blocco in alto di
  Avanzamento giornata. Ogni riga evasa ha `DOCUMENTI_USCITA` = "numero DDT / riga - gg/mm/aaaa" (più DDT separati da
  " · ", il più recente per primo) e il portale **ordina** per quel campo (`N_DOC_USCITA` invece dà errore).
  `impegnato-sync` con `{ddt: true}` (job `fornito-ddt` ogni 3 minuti 5-21 UTC, un giro all'ora) legge le righe con
  `QTA_EVASO` > 0 degli ultimi 100 giorni dal DDT più recente all'indietro fino al limite del giro (7 giorni;
  `giorni_ddt: N` per un giro più lungo) e a fine giro sostituisce quei giorni in `msg_fornito_ddt`. Il portale riceve
  i DDT di un giorno nei giorni dopo (il 10/12 il 7/12 cresceva ancora): la differenza tra le foto era in gran parte
  merce dei giorni prima. Gli ultimi 3 giorni la pagina li segna "in arrivo"; niente più netto stimato.
  La pagina legge `msg_fornito_ddt_giorni`, `msg_fornito_ddt_dettaglio` e `msg_fornito_ddt_stato`; segue editori e
  clienti, non l'EAN. Le foto restano per ordini arrivati e impegnato.
- Sellout Arianna + Amazon da Tableau (`scripts/tableau.mjs`, job `sellout` del workflow Tableau e mensili): la sera
  ultimi 7 giorni + storico + sellout per cliente in Parquet; a mezzogiorno (dal lunedì al sabato, `SOLO_RECENTI`)
  solo gli ultimi 7 giorni (senza sellout per cliente). Se salta, lanciare a mano il workflow "Tableau e mensili" con
  `solo_sellout` (dal 18/12/2026, `SENZA_STORICO`: ultimi 7 giorni anche per cliente, pochi minuti, si può di giorno). Tableau completa i giorni recenti in ritardo e GitHub a volte salta il lancio serale:
  prima di spiegare un sellout strano guardare `msg_sellout_caricati` (copie e ora di caricamento per giorno).
  Dal 13/12/2026 il giro serale lo avvia Supabase (pg_cron `tableau-mensili-avvio` 19:35 UTC → `tableau_mensili_avvia`,
  workflow_dispatch): lo schedule GitHub partiva con ore di ritardo. Ieri e l'altro ieri non ancora in Tableau non
  sono errori (log "non ancora in Tableau"): si riprendono al giro successivo.
  Dal 23/12/2026 (`docs/sql/2026-12-23-sellout-mezzogiorno.sql`) anche il giro di mezzogiorno parte da Supabase (pg_cron
  `tableau-mezzogiorno-avvio` 11 UTC lun-sab → `tableau_giro_avvia('mezzogiorno')`); `tableau_giro_avvia('solo_sellout')` è il lancio
  a mano. "Ieri" nello script è in ora italiana (`giorniFa`). Il sellout di ieri arriva di solito a mezzogiorno, non la sera stessa.
- Esclusioni del sellout (dal 14/12/2026, `docs/sql/2026-12-14-sellout-esclusioni.sql`), **solo PDE Analisi**: regole
  editore + gruppo clienti in `msg_sellout_esclusioni` (oggi Amazon per Mediterranee 58, Arkeios 934, Studio Tesi 992,
  Amrita 995, Hermes 308). `msg_sellout_giorno` e i riepiloghi restano interi (li legge anche la Publisher Edition,
  `ed_sellout_*`). `scripts/sellout_clienti_parquet.py` calcola ogni sera dal Parquet per cliente le copie da togliere
  per giorno ed EAN in `msg_sellout_escluso` (giorni nuovi + quelli non calcolati con la versione attuale delle regole:
  cambiando le regole, la sera dopo ricalcola tutto). Le `msg_sellout_editori/serie/titoli/titolo` le sottraggono; la
  pagina le toglie dal sellout per cliente in DuckDB (`msg_sellout_esclusioni_pagina`). A mezzogiorno non si calcolano:
  i giorni ricaricati a mezzogiorno restano con l'esclusione della sera prima fino al giro serale.
- Avanzamento giornata si apre su oggi (dal 15/12/2026): in alto "Evasioni di oggi" (evaso = ultima foto − prima foto del giorno, più
  le righe uscite dalla coda), sotto i DDT degli ultimi 7 giorni con la riga di oggi evidenziata. I DDT datati oggi nel portale
  quasi non ci sono (3-8 righe al giorno, gli altri arrivano dal giorno dopo): non è un errore del robot. Finestra di 100 giorni
  verificata: le righe evase nuove sono le stesse della foto su un anno. "In partenza adesso" = righe 3-Completo e 4-Pallettizzato
  ancora in coda (`msg_evasioni_in_partenza`, `docs/sql/2026-12-15-evasioni-in-partenza.sql`): è una stima.
  Istogramma lunedì-domenica (`disegnaSettimana`): evaso del giorno (totale PDE) o per data del DDT. Dal 16/12/2026 i giorni già nei
  file Messaggerie usano il fornito lordo del file meno le esclusioni (`msg_analisi_andamento`); le foto valgono solo finché il file
  non c'è e sono segnate "provvisorio". Foto e file non coincidono (11, 14 e 15/12: +12%, -24%, +13% sul lordo del file): il portale ha
  righe che nel file non ci sono e le foto non vedono le registrazioni tra le 21:45 e le 6. Il file porta di solito i DDT del giorno lavorativo prima.
- Evaso per data del documento (dal 16/12/2026 sera, `docs/sql/2026-12-16-evaso-documento.sql`): "Evaso oggi", giorni senza file
  dell'istogramma e tabella delle righe evase vengono dalla edge function `evaso-memoria` (job omonimo ogni 3 minuti 5-21 UTC, un giro
  dura circa un'ora; copia in `supabase/functions/evaso-memoria`): copie evase riga per riga con numero e data del documento, gli stessi del
  file. La pagina legge `msg_evaso_totali`, `msg_evaso_giorno`, `msg_evaso_stato`; se non rispondono torna a `msg_evasioni_*` (punto sotto).
  **Conto estimatorio** (tipo documento `YCE*`, Ubik e Mondadori): la merce parte ma nel file entra solo con la fattura, una volta al mese
  tutta insieme (Ubik 6/11 e 8/12, Mondadori 9/11 e 14/12): fuori dall'evaso, in un riquadro a parte. Scarto sul file: 14/12 +0,1%
  (contando le fatture CE), 15/12 +0,4%. Il "rifornimento Mondadori mai comparso in coda" del 14/12 era una fattura CE. I numeri di
  documento ripartono a gennaio: allora controllare che il giro non si fermi troppo presto.
  Dal 17/12/2026 (`docs/sql/2026-12-17-evaso-estimatorio.sql`): prova del 16/12, primo giorno intero, -0,03% sul file
  (99,97% già visto alle 22:30). Fuori anche YOM, YRUE e YBP. Le fatture CE hanno causale `Y29O` nel file (Ubik 8/12, Mondadori 14/12):
  `msg_bolle_file` (causale di ogni riga di fornito, letta da `msg-bolle-file`, copia in `supabase/functions`, job `msg-bolle-avvia` del mattino, 60 giorni) e
  `msg_estimatorio_fatture`; l'istogramma le toglie dai giorni chiusi e le scrive a parte, gli altri fogli no. `evaso-memoria` v3: di
  giorno solo i documenti di oggi; la passata per DDT solo nel primo giro e dalle 19; a gennaio e febbraio solo per DDT.
  Dal 18/12/2026 (`docs/sql/2026-12-18-evaso-prudente.sql`) l'evaso del portale non deve mai superare il file (scelta di Alberto):
  esclusioni per editore e cliente come nei riepiloghi; righe viste la prima volta già con più documenti contano una sola copia.
- Riserva, evaso dalla coda (16/12/2026, `docs/sql/2026-12-16-evaso-reale.sql`): "Evaso oggi" e i giorni senza file dell'istogramma vengono dalle
  righe uscite dalla coda (`msg_evasioni_totali`, `msg_evasioni_giorno`), non più dalle foto (restano per ordini, impegnato e come riserva).
  Il portale segna 5-Spedito prima di scrivere le copie evase: con evaso 0 si usano le copie ordinate (98% uguali al file). Fuori i
  clienti non in `msg_clienti` e gli editori non ancora in carico. Riga per riga il giorno di uscita è quello del file; scarto
  10, 11 e 15/12: +2,9%, +2,3%, +1,9%. Il 14/12 -30%: rifornimento Mondadori (9.661 righe) mai comparso in coda, si vede solo con il file.
- Righe evase oggi (`docs/sql/2026-12-10-evasioni-coda.sql`): il portale ignora i filtri di testo su `DOCUMENTI_USCITA`
  e il filtro numerico sulla chiave; i filtri "equals" sullo stato e `nOrdini` con `allSelected: false` funzionano.
  `impegnato-sync` con `{coda: true}` (job `evasioni-coda` ogni 3 minuti, un giro all'ora) rilegge le righe negli
  stati 1-4 (e 0 con impegnato) in `msg_evasioni_coda`, poi cerca per numero d'ordine quelle non più in coda e segna
  le spedite (copie evase × prezzo). La pagina legge `msg_evasioni_giorno(p_data, p_livello, p_codici, p_clienti)`
  e `msg_evasioni_stato()`. Una riga diventa evasa quando passa a 5-Spedito (negli stati 1-4 l'evaso è vuoto).
- Situazione rese (dal 9/12/2026): dashboard Tableau Messaggerie `12_Dashboard Rese`, letta ogni sera da
  `scripts/tableau.mjs` con `PARTE=rese` (job `rese` del workflow Tableau e mensili): totale e ogni editore (filtro
  Editore "codice - nome"), 3 stati × ultimi 1-4 mesi più i dettagli per tipo di cliente, in `msg_rese_tableau`.
  La pagina legge `msg_rese_tableau(p_codici)` solo per "in libreria". Dal 10/12/2026 lo stesso job scarica anche i fogli
  nascosti "Titoli/Cliente" (export Campi incrociati, ultimi 6 mesi, tutti gli editori) in `msg_rese_titoli`
  (azione `rese-titoli` di msg-import-automatico): rese aperte in viaggio (senza protocollo), in magazzino e in
  approvazione, per EAN, cliente e data DDT. La pagina le legge con
  `msg_rese_aperte_dati` (vedi sopra); `msg_rese_titoli_riepilogo` ed `_elenco` non le usa più. Rese Digital (`rese-sync`, job `rese-avvio` / `rese-prosegui`) non si usa più.

## Database (Supabase tdflwenlylhctxssatax)

- Database condiviso con PDE Hub, Giro Manager e BookUp: un lavoro pesante qui li rallenta tutti.
- Istanza MICRO (1 GB), Disk IO budget limitato: **mai lavori pesanti di giorno** (ricalcoli, chiusure di mesi, scansioni
  intere di `msg_movimenti`). Di giorno una chiusura ha bloccato tutto il DB per 40 minuti.
- Timeout: `authenticated` 8 s, `service_role` 120 s, job pg_cron 2 min di default (mettere `set statement_timeout` nel comando).
- Import: i movimenti si caricano, `msg_import_da_chiudere` mette il file 'da chiudere', la chiusura
  (`_msg_import_chiudi` passi 1-3) la fa pg_cron: `msg-import-chiudi` di notte, `msg-import-chiudi-mattino` per i giornalieri.
- Le RPC di import usano `_msg_import_autorizzato()`: chi le ricrea deve mantenerlo.
- Riepiloghi: `msg_titolo_giorno`, `msg_editore_giorno`, `msg_cliente_giorno`, `msg_titolo_mese`. I tipi in `msg_cliente_*`
  seguono la regola vecchia: per i tipi con filtro clienti si legge il Parquet (DuckDB-wasm nella pagina).

## Regole sui dati

- Prezzo di copertina alle posizioni 56-62. La 55 NON fa parte del prezzo.
- `leggiPpsvmagg` è duplicato in `index.html`, `importa-ppsvmagg.mjs` e `importa_storico.py`: tenerli uguali.
- Importi a prezzo di copertina (come Tableau). Venduto = Fornito − Reso. Contrasto (cod. 698) resta incluso.
- Novità = rifornimento nell'anno di uscita del titolo. Canale = `msg_clienti_gruppo.canale_gruppo`.
- Confronto con l'anno prima: stesse date di calendario (`datePrima`); con un anno intero o un intervallo dal/al,
  tutto il periodo dell'anno prima. Il confronto segue tutti i filtri.
- Sul reso le variazioni hanno i colori invertiti (un reso che cala è verde).

- Editori esclusi dall'app: `EDITORI_ESCLUSI` in `index.html`, per codice Messaggerie, su tutti i fogli: 188, 766, 786, Passigli 368 e
  Comicon 531 (senza movimenti nel 2026; gli ultimi due falsavano il confronto con il 2025 rispetto al daily di Tableau). La pagina passa alle RPC tutti gli altri editori (`an.base`), non null. Gli altri 9 tolti il 15/12 sono
  rientrati il 16/12 (i totali devono coincidere con il daily) con l'account dato da Alberto in `ACCOUNT_AGGIUNTI`: solo qui, non in
  `ranking_editori`, che è condivisa con BookUp e il Hub.
- Storico di Contrasto (698): i mensili Messaggerie prima di ottobre 2026 non ce l'hanno. Si carica dal CSV Tableau PDEANALISI con
  `scripts/importa_tableau_editore.py` come file 900698 (`docs/sql/2026-12-16-storico-contrasto.sql`: i file da 900000 in su si
  sommano ai riepiloghi, non li rifanno). Il netto è stimato con lo sconto medio per canale, il lancio non c'è.
- Contrasto nascosto a tempo (dal 21/12/2026, `NASCOSTI` in `index.html`): da gennaio 2025 a settembre 2026 fuori da fornito, reso e
  fatturato fino al 31/12/2026; dal 1° gennaio 2027 la pagina lo mostra da sola. Solo nella pagina, database e Parquet interi.
  Il sellout e il foglio Rese (che deve tornare con Tableau) non lo seguono. Scaduto il termine il codice si può togliere.
- I codici editore del portale hanno tre cifre (022), quelli di `msg_titoli` no (22): passare sempre da `codiciPortale`.

## Lavoro

- Il repo è pubblico: niente dati dei file Messaggerie, chiavi o nomi di clienti nei file versionati.
  I mensili stanno in `C:\Users\simolaa\storico mama filezilla`, fuori dal repo.
- La chiave dell'import (`MSG_IMPORT_CRON_KEY` = `app_secrets.msg_import_cron`) non va mai letta, stampata o messa nei comandi.
- Modificare `index.html` con Edit, non con `sed -i` (cambia i fine riga di tutto il file).
- Provare le modifiche alla pagina nel browser integrato prima di pubblicare. Commit e push solo dopo il "vai" dell'utente.
