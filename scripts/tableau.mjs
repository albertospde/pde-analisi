// Sell-out Arianna + Amazon da Tableau Cloud (Messaggerie) al database di PDE Analisi.
//
// Tableau non dà API all'utenza PDE: lo script entra come una persona (Playwright, Chromium senza finestra)
// con l'utenza Messaggerie salvata nel Vault di Supabase (tableau_utente, tableau_password: GitHub il 2/12/2026
// rifiutava i nuovi secrets), che dà la edge function con la chiave dell'import; poi scarica il CSV del foglio
// "PDE ANALISI sellout" (cartella Alberto_daRPP) un giorno alla volta: aggiungendo ".csv" all'indirizzo di
// una vista Tableau dà i dati del foglio, e il filtro "Data di riferimento" si sceglie dall'indirizzo.
// Le righe (data, EAN, copie fatturate, copie vendute in cassa) vanno alla edge function msg-import-automatico
// (azione "sellout", tabella msg_sellout_giorno, docs/sql/2026-12-03-sellout-tableau.sql).
//
// Ogni sera: gli ultimi GIORNI_RECENTI giorni (Tableau li aggiorna anche dopo) più, finché non è finito,
// un pezzo dello storico dal 1/1/2025 (al massimo MAX_STORICO giorni per passaggio, dal più recente).
// Nei messaggi solo date e conteggi.
//
// Dal 9/12/2026 anche il sellout per cliente: foglio "PDE ANALISI sellout clienti" (stesso foglio con il codice
// destinatario merci). Troppo grande per il database: i giorni scaricati vanno in CARTELLA_CLI (un JSON per
// giorno) e scripts/sellout_clienti_parquet.py li mette nei Parquet mensili del bucket msg-parquet.
import { chromium } from "playwright";
import { mkdirSync, writeFileSync } from "node:fs";

const FN_URL = "https://tdflwenlylhctxssatax.supabase.co/functions/v1/msg-import-automatico";
const ANON_KEY = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InRkZmx3ZW5seWxoY3R4c3NhdGF4Iiwi" +
  "cm9sZSI6ImFub24iLCJpYXQiOjE3NzYzMzgyNzYsImV4cCI6MjA5MTkxNDI3Nn0.l35qEL7LOvyYuI1McQlVqj4vbyTqmlevcmqWbTGYi2Q";
const SITO = "https://eu-west-1a.online.tableau.com";
const VISTA = "/t/gruppoemmelibri/views/Alberto_daRPP/PDEANALISIsellout";
const INIZIO_STORICO = "2025-01-01";
const GIORNI_RECENTI = 7;
const MAX_STORICO = Number(process.env.MAX_STORICO || 150);
const PARALLELI = 2;
const BLOCCO = 5000;
const VISTA_CLI = "/t/gruppoemmelibri/views/Alberto_daRPP/PDEANALISIselloutclienti";
const MAX_STORICO_CLI = Number(process.env.MAX_STORICO_CLI || 120);
const BUDGET_CLI_MS = Number(process.env.BUDGET_CLI_MIN || 75) * 60000;   // il job ha 120 minuti in tutto
const CARTELLA_CLI = "sellout_clienti_out";

if (!process.env.MSG_IMPORT_CRON_KEY) { console.error("Manca la variabile MSG_IMPORT_CRON_KEY"); process.exit(1); }
let UTENZA = null;   // { utente, password }: dal Vault di Supabase (azione "tableau-accesso")

async function job(azione, dati = {}) {
  for (let t = 1; ; t++) {
    const res = await fetch(FN_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${ANON_KEY}`, "x-cron-key": process.env.MSG_IMPORT_CRON_KEY },
      body: JSON.stringify({ azione, ...dati }),
    });
    if (res.ok) return res.json();
    const testo = (await res.text()).slice(0, 300);
    if (t >= 3 || ![502, 503, 504, 520, 521, 522, 523, 524, 546].includes(res.status)) throw new Error(`${azione}: ${res.status} ${testo}`);
    await new Promise((r) => setTimeout(r, 5000 * t));
  }
}

const iso = (d) => d.toISOString().slice(0, 10);
// Data italiana di N giorni fa (dal 23/12/2026): con l'ora UTC un giro partito tra mezzanotte e l'una (le due d'estate)
// credeva di essere ancora al giorno prima e saltava il giorno appena chiuso
const giorniFa = (n, adesso = new Date()) => iso(new Date(Date.parse(adesso.toLocaleDateString("sv-SE", { timeZone: "Europe/Rome" })) - n * 86400000));
function giorniTra(dal, al) {
  const out = [];
  for (let d = new Date(dal + "T00:00:00Z"); iso(d) <= al; d.setUTCDate(d.getUTCDate() + 1)) out.push(iso(d));
  return out;
}

function righeCsv(testo, sep = ",") {
  const righe = [];
  let campo = "", riga = [], q = false;
  for (let i = 0; i < testo.length; i++) {
    const c = testo[i];
    if (q) {
      if (c === '"' && testo[i + 1] === '"') { campo += '"'; i++; } else if (c === '"') q = false; else campo += c;
    } else if (c === '"' && campo === "") q = true;
    else if (c === sep) { riga.push(campo); campo = ""; }
    else if (c === "\n" || c === "\r") {
      if (c === "\r" && testo[i + 1] === "\n") i++;
      riga.push(campo); campo = "";
      if (riga.some((x) => x !== "")) righe.push(riga);
      riga = [];
    } else campo += c;
  }
  if (campo !== "" || riga.length) { riga.push(campo); righe.push(riga); }
  return righe;
}
const numero = (s) => Number(String(s || "").replace(/\./g, "").replace(",", ".")) || 0;

// Accesso (visto il 2/12/2026): Tableau (sso.online.tableau.com, nome utente) → Keycloak di Messaggerie
// (kc.messaggerie.it, scelta "Utenza del portale MeLi") → portale MeLi (auth.messaggerielibri.it, Username e
// Password) → di nuovo Tableau. Se la pagina cambia, il messaggio d'errore dice solo su quale sito si è fermato.
const ACCEDI = 'button[type="submit"], input[type="submit"], button:has-text("Accedi"), button:has-text("Sign In")';
async function entra(page) {
  const dove = () => { try { return new URL(page.url()).hostname; } catch { return "?"; } };
  const passo = async (nome, fn) => {
    try { await fn(); } catch (e) {
      // Il testo visibile della pagina (senza i campi compilati) dice cosa chiede: va solo nel registro del DB
      const testo = await page.locator("body").innerText({ timeout: 5000 }).catch(() => "");
      const err = new Error(`Accesso a Tableau fermo al passo "${nome}" su ${dove()}: ${String(e.message || e).split("\n")[0]}`);
      err.pagina = testo.replace(/\s+/g, " ").slice(0, 400);
      throw err;
    }
  };
  await page.goto(SITO + VISTA, { waitUntil: "domcontentloaded", timeout: 120000 });
  await passo("nome utente Tableau", async () => {
    const email = page.locator('input[type="email"], input[name="email"], input[name="username"]').first();
    await email.waitFor({ timeout: 60000 });
    await email.click();
    // La prima pagina vuole la mail (tableau_mail); il portale MeLi poi il suo nome utente (tableau_utente)
    await email.pressSequentially(UTENZA.mail || UTENZA.utente, { delay: 30 });
    await email.press("Enter");
    await page.waitForURL((u) => !u.hostname.startsWith("sso."), { timeout: 30000 }).catch(async () => {
      await page.locator(ACCEDI.split(", ").map((s) => s + ":visible").join(", ")).first().click();
      await page.waitForURL((u) => !u.hostname.startsWith("sso."), { timeout: 60000 });
    });
  });
  if (dove().startsWith("kc.")) {
    await passo("scelta Utenza del portale MeLi", async () => {
      await page.locator('a[href*="/broker/PortaleMeLiPRD/"]').click({ timeout: 60000 });
      await page.waitForURL((u) => !u.hostname.startsWith("kc."), { timeout: 60000 });
    });
  }
  if (!dove().endsWith("online.tableau.com")) {
    await passo("utente e password del portale", async () => {
      const utente = page.locator('input[name="Username"], input[name="username"], input[type="email"]').first();
      await utente.waitFor({ timeout: 60000 });
      await utente.fill(UTENZA.utente);
      // Il portale chiede prima il nome utente ("CONTINUA") e la password nella pagina dopo
      const pwd = page.locator('input[type="password"]:visible').first();
      if (!(await pwd.count())) {
        await utente.press("Enter");
        await pwd.waitFor({ timeout: 60000 });
      }
      await pwd.fill(UTENZA.password);
      await pwd.press("Enter");
    });
  }
  await passo("ritorno a Tableau", () =>
    page.waitForURL((u) => u.hostname.endsWith("online.tableau.com") && !u.hostname.startsWith("sso."), { timeout: 120000 }));
  // Prova che la sessione funziona: la testata del CSV
  const prova = await scaricaGiorno(page, giorniFa(2));
  if (!prova.ok) throw new Error(`Accesso a Tableau non riuscito (CSV: ${prova.stato})`);
}

async function scaricaGiorno(page, giorno, vista = VISTA) {
  const url = `${vista}.csv?` + new URLSearchParams({ "Data di riferimento": giorno });
  return page.evaluate(async (u) => {
    const r = await fetch(u, { credentials: "include" });
    const t = await r.text();
    return { ok: r.ok && t.startsWith("Anno di"), stato: r.status, testo: t };
  }, url);
}

function convertiGiorno(giorno, testo) {
  const [testa, ...dati] = righeCsv(testo);
  const i = Object.fromEntries(testa.map((k, n) => [k.trim(), n]));
  const cEan = i["EAN13 anagrafica"], cFt = i["a.Q.tà Fatturato Totale"], cSo = i["a.Q.tà Sellout Arianna+Amazon"];
  if ([cEan, cFt, cSo].some((x) => x === undefined)) throw new Error(`Colonne del foglio cambiate: ${testa.join(" | ")}`);
  const somma = new Map();
  for (const r of dati) {
    const ean = (r[cEan] || "").trim();
    if (!/^\d{8,14}$/.test(ean)) continue;
    const x = somma.get(ean) || { data: giorno, ean, so: 0, ft: 0 };
    x.so += numero(r[cSo]); x.ft += numero(r[cFt]);
    somma.set(ean, x);
  }
  return [...somma.values()];
}

// Sellout per cliente di un giorno: [ean, codice cliente (8 cifre), copie], solo le righe con copie ≠ 0
function convertiClienti(testo) {
  const [testa, ...dati] = righeCsv(testo);
  const i = Object.fromEntries(testa.map((k, n) => [k.trim(), n]));
  const cEan = i["EAN13 anagrafica"], cCli = i["Dest. Merci (cod.)"], cSo = i["a.Q.tà Sellout Arianna+Amazon"];
  if ([cEan, cCli, cSo].some((x) => x === undefined)) throw new Error(`Colonne del foglio clienti cambiate: ${testa.join(" | ")}`);
  const somma = new Map();
  for (const r of dati) {
    const ean = (r[cEan] || "").trim(), so = numero(r[cSo]);
    let cli = (r[cCli] || "").trim();
    if (!/^\d{8,14}$/.test(ean) || !so) continue;
    // Tableau dà il codice a 10 cifre ("00" + codice): l'anagrafica di PDE Analisi usa le ultime 8
    if (/^\d+$/.test(cli)) cli = cli.padStart(10, "0").slice(-8);
    const k = ean + "|" + cli;
    somma.set(k, (somma.get(k) || 0) + so);
  }
  return [...somma].map(([k, so]) => [...k.split("|"), so]);
}

/* ── Situazione rese (PARTE=rese, docs/sql/2026-12-09-rese-tableau.sql) ──
   Dashboard Messaggerie "12_Dashboard Rese": il CSV della dashboard dà un riepilogo (rese, clienti, copie dichiarate,
   valore lordo) per lo stato scelto con il filtro "Stato Resa " (con lo spazio) e il periodo "Ultimi N mesi"; le due
   viste di dettaglio danno spedite / in approvazione per tipo di cliente. Tutto per il totale e per ogni editore
   (filtro Editore "codice - nome", letto dalla tendina della dashboard). Circa 15 CSV per editore, ~30 minuti.
   Prima, dal 10/12/2026 (docs/sql/2026-12-10-rese-titoli.sql): i fogli nascosti "Titoli/Cliente" delle due viste
   di dettaglio, scaricati come "Campi incrociati" (il .csv dell'indirizzo dà solo il primo foglio), ultimi 6 mesi,
   tutti gli editori in un file: rese aperte titolo per titolo, in msg_rese_titoli. */
const RESE = "/t/gruppoemmelibri/views/12_DashboardRese";
const STATI_RESA = ["In lavorazione in libreria", "Spedita o in magazzino MeLi", "Lavorata"];
const PARALLELI_RESE = 3;
const importo = (s) => numero(String(s || "").replace(/[^\d,.-]/g, ""));

async function editoriRese(page) {
  await page.goto(SITO + RESE + "/DashboardRese?:embed=y", { waitUntil: "domcontentloaded", timeout: 120000 });
  await page.locator("h3.FilterTitle").first().waitFor({ timeout: 120000 });
  return page.evaluate(async () => {
    const h = [...document.querySelectorAll("h3.FilterTitle")].find((x) => x.textContent.includes("Filtra Editore"));
    let p = h; for (let i = 0; i < 4 && p; i++) p = p.parentElement;
    const b = p?.querySelector("span.tabComboBox");
    if (!b) return [];
    const r = b.getBoundingClientRect();
    for (const t of ["pointerdown", "mousedown", "pointerup", "mouseup", "click"]) b.dispatchEvent(new MouseEvent(t, { bubbles: true, clientX: r.x + 5, clientY: r.y + 5 }));
    await new Promise((ok) => setTimeout(ok, 3000));
    return [...new Set([...document.querySelectorAll("a")].map((a) => a.textContent).filter((t) => /^\s*\w{2,4} - /.test(t)).map((t) => t.trim()))];
  });
}

async function csvRese(page, vista, filtri) {
  const url = `${RESE}/${vista}.csv?` + new URLSearchParams(filtri);
  // Tableau ogni tanto risponde 500 su un singolo editore: ritenta fino a 3 volte prima di dare errore
  let r;
  for (let tentativo = 1; tentativo <= 3; tentativo++) {
    r = await page.evaluate(async (u) => {
      const x = await fetch(u, { credentials: "include" });
      return { stato: x.status, testo: await x.text() };
    }, url);
    if (r.stato === 200 || (r.stato < 500 && r.stato !== 429)) break;
    if (tentativo < 3) await page.waitForTimeout(tentativo * 10000);
  }
  if (r.stato !== 200) throw new Error(`${vista} ${r.stato}`);
  return righeCsv(r.testo);
}

// Codice editore come in msg_titoli: Tableau scrive "058", il database "58"
const codEditore = (s) => String(s || "").trim().replace(/^0+(?=.)/, "");

// Tutte le righe di un editore (editore = "codice - nome", null = totale).
// Un editore senza rese in uno stato dà un CSV vuoto (nessuna testata): conta zero.
async function righeRese(page, editore) {
  const cod = editore ? codEditore(editore.split(" - ")[0]) : "";
  const f = editore ? { Editore: editore } : {};
  const out = [];
  for (const stato of STATI_RESA) {
    for (const n of [1, 2, 3, 4]) {
      const [testa, ...dati] = await csvRese(page, "DashboardRese", { ...f, "Stato Resa ": stato, "Ultimi N mesi": String(n) });
      if (!testa) { out.push({ editore_cod: cod, vista: "stato", stato, n_mesi: n, rese: 0, clienti: 0, copie: 0, valore: 0 }); continue; }
      const i = Object.fromEntries(testa.map((k, j) => [k.trim(), j]));
      if (i["Num. Rese"] === undefined) throw new Error(`Colonne della dashboard rese cambiate: ${testa.join(" | ")}`);
      const x = dati.find((r) => (r[i["Stato Resa"]] || "").trim() === stato);
      out.push({ editore_cod: cod, vista: "stato", stato, n_mesi: n, rese: x ? importo(x[i["Num. Rese"]]) : 0,
        clienti: x ? importo(x[i["Num. Clienti"]]) : 0, copie: x ? importo(x[i["Qta Dichiarata (posizione)"]]) : 0,
        valore: x ? importo(x[i["Valore Resa Lordo"]]) : 0 });
    }
  }
  for (const [vista, nome, stato] of [["dett_sped", "Dettaglioresespediteoinmag_MeLi", "Spedita o in magazzino MeLi"], ["dett_appr", "Dettaglioreseinapprovazione", "In approvazione"]]) {
    const [testa, ...dati] = await csvRese(page, nome, f);
    if (!testa) continue;
    if (testa.join("|") !== "Dettaglio|Nomi misure|Valori misure") throw new Error(`Colonne del dettaglio rese cambiate: ${testa.join(" | ")}`);
    const per = new Map();
    for (const [det, misura, val] of dati) {
      const k = (det || "").trim() || "Non indicato";
      const x = per.get(k) || { editore_cod: cod, vista, stato, n_mesi: 0, dettaglio: k, rese: 0, clienti: 0, copie: 0, valore: 0 };
      const campo = { "Num. Rese": "rese", "Num. Clienti": "clienti", "Qta Dichiarata (posizione)": "copie", "Valore Resa Lordo": "valore" }[(misura || "").trim()];
      if (campo) x[campo] = campo === "valore" ? Math.round(importo(val) * 100) / 100 : Math.round(importo(val));
      per.set(k, x);
    }
    out.push(...per.values());
  }
  return out;
}

/* Rese aperte titolo per titolo (docs/sql/2026-12-10-rese-titoli.sql): foglio "Titoli/Cliente" delle due viste di
   dettaglio, che si riempie con il parametro On-Off = On. Non ha un indirizzo .csv: si scarica come farebbe una
   persona (Scarica → Campi incrociati → foglio → CSV). Tutti gli editori PDE insieme, ultimi 6 mesi (il massimo).
   Il file è separato da tabulazioni, spesso UTF-16; la seconda riga è il totale complessivo. */
const TITOLI_RESE = [
  { vista: "sped", nome: "Dettaglioresespediteoinmag_MeLi", foglio: "Titoli/Cliente" },
  { vista: "appr", nome: "Dettaglioreseinapprovazione", foglio: "Titoli/Cliente (In approvazione)" },
];
const BLOCCO_RESE = 3000;

function testoScaricato(buf) {
  if (buf[0] === 0xff && buf[1] === 0xfe) return buf.subarray(2).toString("utf16le");
  if (buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf) return buf.subarray(3).toString("utf8");
  return buf.toString("utf8");
}
const dataIso = (s) => { const m = String(s || "").trim().match(/^(\d{2})\/(\d{2})\/(\d{4})$/); return m ? `${m[3]}-${m[2]}-${m[1]}` : null; };

async function scaricaTitoliRese(page, t) {
  const q = new URLSearchParams({ ":embed": "y", ":toolbar": "top", "On-Off": "On", "Ultimi N mesi": "6" });
  await page.goto(`${SITO}${RESE}/${t.nome}?${q}`, { waitUntil: "domcontentloaded", timeout: 120000 });
  await page.locator("h3.FilterTitle").first().waitFor({ timeout: 120000 });
  await page.waitForTimeout(5000);
  await page.locator('[data-tb-test-id="viz-viewer-toolbar-button-download"]').click({ timeout: 60000 });
  await page.getByRole("menuitem", { name: /Campi incrociati|Crosstab/i }).click({ timeout: 30000 });
  const dlg = page.getByRole("dialog");
  await dlg.getByRole("option", { name: t.foglio, exact: true }).click({ timeout: 30000 });
  await dlg.locator('[data-tb-test-id="crosstab-options-dialog-radio-csv-RadioButton"]').check({ force: true });
  const [dl] = await Promise.all([
    page.waitForEvent("download", { timeout: 300000 }),
    dlg.locator("button").filter({ hasText: /^\s*Scarica\s*$/ }).last().click(),
  ]);
  const chunks = [];
  for await (const c of await dl.createReadStream()) chunks.push(c);
  const [testa, ...dati] = righeCsv(testoScaricato(Buffer.concat(chunks)), "\t");
  if (!testa) throw new Error(`${t.foglio}: file vuoto`);
  const i = Object.fromEntries(testa.map((k, n) => [k.trim(), n]));
  for (const c of ["Dest Merci (cod.)", "Ean13", "Resa Num", "Qta Dichiarata (posizione)", "Valore Resa Lordo"])
    if (i[c] === undefined) throw new Error(`Colonne di ${t.foglio} cambiate: ${testa.join(" | ")}`);
  const v = (r, c) => (i[c] === undefined ? "" : String(r[i[c]] ?? "").trim());
  let totale = null;
  const righe = [];
  for (const r of dati) {
    if (v(r, "Gruppo Clienti Cod") === "Totale complessivo" || v(r, "Ean13") === "Totale") { totale = importo(v(r, "Qta Dichiarata (posizione)")); continue; }
    let cli = v(r, "Dest Merci (cod.)");
    if (/^\d+$/.test(cli)) cli = cli.padStart(10, "0").slice(-8);
    righe.push({ resa_num: v(r, "Resa Num"), cliente_cod: cli, cliente_des: v(r, "Dest. Merci"), gruppo_des: v(r, "Gruppo Clienti Des"),
      committente: v(r, "Committente"), editore_cod: codEditore(v(r, "Editore Cod")), ean: v(r, "Ean13"), titolo: v(r, "Titolo"),
      autore: v(r, "Autore"), protocollo: v(r, "Protocollo Magazzino Num"), ddt_num: v(r, "Ddt Num"), data_ddt: dataIso(v(r, "Data Ddt")),
      copie: Math.round(importo(v(r, "Qta Dichiarata (posizione)"))), valore: importo(v(r, "Valore Resa Lordo")) });
  }
  const copie = righe.reduce((s, r) => s + r.copie, 0);
  if (totale !== null && Math.abs(totale - copie) > 0) console.log(`${t.foglio}: copie ${copie} contro il totale Tableau ${totale}`);
  return righe;
}

async function caricaTitoliRese(page, oggi) {
  let esito = [];
  for (const t of TITOLI_RESE) {
    try {
      const righe = await scaricaTitoliRese(page, t);
      for (let s = 0; s < righe.length || s === 0; s += BLOCCO_RESE) {
        const fine = s + BLOCCO_RESE >= righe.length;
        await job("rese-titoli", { data: oggi, vista: t.vista, righe: righe.slice(s, s + BLOCCO_RESE), inizio: s === 0, fine });
      }
      esito.push(`${t.vista} ${righe.length} righe`);
    } catch (e) {
      esito.push(`${t.vista} ERRORE ${String(e.message || e).split("\n")[0].slice(0, 200)}`);
    }
  }
  console.log("Titoli/Cliente: " + esito.join(", "));
  return esito;
}

async function mainRese() {
  const oggi = new Date().toLocaleDateString("sv-SE", { timeZone: "Europe/Rome" });
  const browser = await chromium.launch();
  const ctx = await browser.newContext({ locale: "it-IT", viewport: { width: 1600, height: 1000 }, acceptDownloads: true });
  const page = await ctx.newPage();
  let errori = 0, ok = 0, editori = [], titoli = [];
  try {
    await entra(page);
    titoli = await caricaTitoliRese(page, oggi);
    // A mezzogiorno (SOLO_TITOLI=1) solo le rese titolo per titolo: pochi secondi, per vedere quanto è stato lavorato
    if (process.env.SOLO_TITOLI) {
      const ko = titoli.filter((x) => x.includes("ERRORE")).length;
      const msg = `Rese Tableau (solo titoli): ${titoli.join(", ")}`;
      console.log(msg);
      await job("registra", { ok: ko === 0, messaggio: msg });
      process.exitCode = ko ? 1 : 0;
      return;
    }
    editori = await editoriRese(page).catch((e) => { console.log(`Elenco editori non letto: ${String(e.message || e).slice(0, 200)}`); return []; });
    console.log(`Rese: totale e ${editori.length} editori`);
    // Prima si legge il totale (se non riesce, inutile andare avanti), ma si salva per ultimo: msg_rese_tableau prende
    // il giorno più recente che ha il totale, e con gli editori ancora a metà la pagina mostrerebbe somme parziali
    const totale = await righeRese(page, null);
    let k = 0;
    const lavora = async () => {
      while (k < editori.length) {
        const ed = editori[k++];
        try {
          await job("rese-tableau", { data: oggi, righe: await righeRese(page, ed) });
          ok++;
        } catch (e) {
          errori++;
          console.log(`${ed.split(" - ")[0]}: ERRORE ${String(e.message || e).slice(0, 200)}`);
        }
      }
    };
    await Promise.all(Array.from({ length: PARALLELI_RESE }, lavora));
    await job("rese-tableau", { data: oggi, righe: totale, fine: true });
  } finally {
    await browser.close();
  }
  const erroriTitoli = titoli.filter((x) => x.includes("ERRORE")).length;
  const msg = `Rese Tableau: totale e ${ok} editori su ${editori.length}, ${errori} con errori; titoli: ${titoli.join(", ")}`;
  console.log(msg);
  await job("registra", { ok: errori === 0 && erroriTitoli === 0 && editori.length > 0, messaggio: msg });
  process.exit(errori || erroriTitoli ? 1 : 0);
}

async function main() {
  UTENZA = await job("tableau-accesso");
  if (!UTENZA?.utente || !UTENZA?.password) throw new Error("Utenza Tableau mancante nel Vault (tableau_utente, tableau_password)");
  if (process.env.PARTE === "rese") return mainRese();
  const ieri = giorniFa(1);
  const giaFatti = new Set(((await job("sellout-giorni")).giorni || []).map((g) => g.data));
  const recenti = giorniTra(giorniFa(GIORNI_RECENTI), ieri);
  // A mezzogiorno (SOLO_RECENTI=1, dal 10/12/2026) solo gli ultimi 7 giorni, senza storico né sellout per cliente:
  // recupera i giorni che Tableau completa in ritardo e le sere in cui GitHub salta il lancio a orario
  const soloRecenti = !!process.env.SOLO_RECENTI;
  // Lancio a mano "solo sellout recenti" (SENZA_STORICO=1, dal 18/12/2026): ultimi 7 giorni, anche per cliente, senza storico
  const senzaStorico = soloRecenti || !!process.env.SENZA_STORICO;
  const storico = senzaStorico ? [] : giorniTra(INIZIO_STORICO, ieri).filter((g) => !giaFatti.has(g) && !recenti.includes(g)).reverse().slice(0, MAX_STORICO);
  const coda = [...recenti.reverse(), ...storico];
  console.log(`Sell-out: ${recenti.length} giorni recenti, ${storico.length} dello storico (già caricati ${giaFatti.size})`);

  const browser = await chromium.launch();
  const page = await (await browser.newContext({ locale: "it-IT" })).newPage();
  let righeTot = 0, errori = 0;
  // Ieri e l'altro ieri possono non essere ancora in Tableau (lo aggiorna in mattinata): se il CSV non ha i dati
  // non è un errore, il giorno resta da caricare e lo riprende il giro successivo (dal 13/12/2026: GitHub lancia
  // spesso il giro delle 19:30 UTC la mattina dopo, quando "ieri" è il giorno appena chiuso)
  const recente = (g) => g >= giorniFa(2);
  const nonPronti = new Set();
  try {
    await entra(page);
    console.log("Entrato in Tableau");
    let k = 0;
    const lavora = async () => {
      while (k < coda.length) {
        const giorno = coda[k++];
        try {
          const r = await scaricaGiorno(page, giorno);
          if (!r.ok && r.stato === 200 && recente(giorno)) { nonPronti.add(giorno); console.log(`${giorno}: non ancora in Tableau, si riprende al prossimo giro`); continue; }
          if (!r.ok) throw new Error(`CSV ${r.stato}`);
          const righe = convertiGiorno(giorno, r.testo);
          for (let j = 0; j < Math.max(righe.length, 1); j += BLOCCO) {
            await job("sellout", { righe: righe.slice(j, j + BLOCCO), giorni: j === 0 ? [giorno] : null });
          }
          righeTot += righe.length;
          console.log(`${giorno}: ${righe.length} EAN, ${righe.reduce((s, x) => s + x.so, 0)} copie vendute`);
        } catch (e) {
          errori++;
          console.log(`${giorno}: ERRORE ${String(e.message || e).slice(0, 200)}`);
        }
      }
    };
    await Promise.all(Array.from({ length: PARALLELI }, lavora));

    // Sellout per cliente: ultimi giorni e un pezzo di storico, finché c'è tempo (non a mezzogiorno)
    if (!soloRecenti) try {
      const fattiCli = new Set(((await job("sellout-clienti-giorni")).giorni || []).map((g) => g.data));
      const recentiCli = giorniTra(giorniFa(GIORNI_RECENTI), ieri).reverse();
      const storicoCli = senzaStorico ? [] : giorniTra(INIZIO_STORICO, ieri).filter((g) => !fattiCli.has(g) && !recentiCli.includes(g)).reverse().slice(0, MAX_STORICO_CLI);
      const codaCli = [...recentiCli, ...storicoCli];
      console.log(`Sell-out per cliente: ${recentiCli.length} giorni recenti, ${storicoCli.length} dello storico (già salvati ${fattiCli.size})`);
      mkdirSync(CARTELLA_CLI, { recursive: true });
      const t0 = Date.now();
      let kc = 0, okCli = 0;
      // Foglio non (ancora) pubblicato in Tableau: si salta questa parte senza segnare la serata come fallita
      const prova = codaCli.length ? await scaricaGiorno(page, codaCli[0], VISTA_CLI) : { ok: true };
      if (prova.stato === 404) { console.log("Sell-out per cliente: foglio PDE ANALISI sellout clienti non trovato, saltato"); kc = codaCli.length; }
      const lavoraCli = async () => {
        while (kc < codaCli.length && Date.now() - t0 < BUDGET_CLI_MS) {
          const giorno = codaCli[kc++];
          try {
            const r = await scaricaGiorno(page, giorno, VISTA_CLI);
            if (!r.ok && r.stato === 200 && recente(giorno)) { console.log(`${giorno} clienti: non ancora in Tableau, si riprende al prossimo giro`); continue; }
            if (!r.ok) throw new Error(`CSV ${r.stato}`);
            const righe = convertiClienti(r.testo);
            writeFileSync(`${CARTELLA_CLI}/${giorno}.json`, JSON.stringify(righe));
            okCli++;
            console.log(`${giorno} clienti: ${righe.length} righe, ${righe.reduce((s, x) => s + x[2], 0)} copie`);
          } catch (e) {
            errori++;
            console.log(`${giorno} clienti: ERRORE ${String(e.message || e).slice(0, 200)}`);
          }
        }
      };
      await Promise.all(Array.from({ length: PARALLELI }, lavoraCli));
      console.log(`Sell-out per cliente: ${okCli} giorni scaricati`);
    } catch (e) {
      errori++;
      console.log(`Sell-out per cliente: ERRORE ${String(e.message || e).slice(0, 200)}`);
    }
  } finally {
    await browser.close();
  }
  const attesa = nonPronti.size ? `, ${nonPronti.size} non ancora in Tableau (${[...nonPronti].sort().join(", ")})` : "";
  const msg = `Sell-out Tableau${soloRecenti ? " (mezzogiorno, ultimi 7 giorni)" : ""}: ${coda.length - errori - nonPronti.size} giorni caricati (${righeTot} righe), ${errori} con errori${attesa}`;
  console.log(msg);
  await job("registra", { ok: errori === 0, messaggio: msg });
  process.exit(errori ? 1 : 0);
}

main().catch(async (e) => {
  console.error(String(e.message || e).slice(0, 500));
  const pagina = e.pagina ? ` · pagina: ${e.pagina}` : "";
  try { await job("registra", { ok: false, messaggio: `${process.env.PARTE === "rese" ? "Rese" : "Sell-out"} Tableau non riuscito:${String(e.message || e).slice(0, 300)}${pagina}` }); } catch {}
  process.exit(1);
});
