// impegnato-sync (PDE Analisi): ogni mattina presto legge il portafoglio ordini
// Messaggerie (poc.messaggerielibri.it, utenza condivisa) sugli ultimi N giorni
// (default 100) e salva impegnato e prenotato (copie e valore a prezzo di copertina)
// per tipo documento, editore e stato di avanzamento dell'ordine (STATUS_CONSEGNA) in msg_impegnato.
// Il prenotato si salva anche titolo per titolo (msg_prenotato_titoli) con stato vendita e risposta editore,
// per distinguere i titoli non ancora usciti (0-0) da quelli in vendita senza giacenza (da far rifornire all'editore).
// v8: ogni riga si salva anche sommata per fase, tipo, editore, stato, EAN e cliente in msg_impegnato_righe
// (filtro per EAN e spacchettato per canale, gruppo e cliente nel foglio Avanzamento evasioni). Si tengono 2 giorni.
// v9: { foto: true } fotografa i totali del portafoglio (evaso, fornito lordo, ordini di oggi) in msg_portafoglio_foto,
// ogni 15 minuti di giorno (job portafoglio-foto): fornito della giornata nel foglio "Avanzamento giornata".
// v10: finestra della foto a un anno; { coda: true } (job evasioni-coda) segue riga per riga le righe pronte a partire e
// segna quelle spedite (msg_evasioni_coda): evaso di oggi per editore, canale e cliente.
// v11: { ddt: true } (job fornito-ddt) legge le righe evase per data del DDT (msg_fornito_ddt): fornito giorno per giorno.
// { ddt: true, giorni_ddt: N } apre subito un giro che rilegge N giorni (primo riempimento).
// Lavora a pezzi: ogni chiamata riprende da msg_impegnato_stato finché il giro del giorno è fatto.
// Chiamata solo da pg_cron con header x-cron-key = app_secrets.impegnato_cron.
// Login SAML e CookieJar ripresi da rpn-inevasi / rpn-sync (con il login a due passi).
import { createClient } from "jsr:@supabase/supabase-js@2";

const MELI_POC_BASE = "https://poc.messaggerielibri.it";
const json = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { "Content-Type": "application/json" } });
const admin = () => createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

class CookieJar {
  private c = new Map<string, string>();
  applyResponse(res: Response) {
    const h = res.headers as unknown as { getSetCookie?: () => string[] };
    for (const sc of (typeof h.getSetCookie === "function" ? h.getSetCookie() : [])) {
      const pair = sc.split(";")[0]; const i = pair.indexOf("=");
      if (i > -1) { const n = pair.slice(0, i).trim(); if (n) this.c.set(n, pair.slice(i + 1).trim()); }
    }
  }
  header() { return Array.from(this.c.entries()).map(([k, v]) => `${k}=${v}`).join("; "); }
}
const dec = (s: string) => s.replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'");
const attr = (tag: string, n: string) => { const m = tag.match(new RegExp(n + "\\s*=\\s*['\"]([^'\"]*)['\"]", "i")); return m ? m[1] : null; };
const hasPwd = (h: string) => /<input[^>]*type\s*=\s*['"]password['"]/i.test(h);
// Il login Messaggerie ora chiede prima solo il nome utente: anche quel form va riconosciuto.
const isLogin = (h: string) => hasPwd(h) || /<input[^>]*name\s*=\s*['"]Username['"]/i.test(h);
const formAction = (h: string) => { const m = h.match(/<form[^>]*action\s*=\s*['"]([^'"]+)['"]/i); return m ? m[1] : null; };
const hidden = (h: string) => {
  const o: Record<string, string> = {}; const re = /<input[^>]*>/gi; let m: RegExpExecArray | null;
  while ((m = re.exec(h))) { const t = m[0]; if (!/type\s*=\s*['"]hidden['"]/i.test(t)) continue; const n = attr(t, "name"); if (n) o[n] = dec(attr(t, "value") ?? ""); }
  return o;
};
const resolve = (raw: string, base: string) => raw.startsWith("/") ? new URL(raw, base).toString() : raw;

async function pocLogin(username: string, password: string): Promise<CookieJar> {
  const jar = new CookieJar();
  let res = await fetch(`${MELI_POC_BASE}/auth/saml/login`, { headers: { Cookie: jar.header() }, redirect: "manual" });
  jar.applyResponse(res);
  let html = "";
  for (let hops = 0; hops < 25; hops++) {
    if ([301, 302, 303].includes(res.status)) {
      const next = res.headers.get("location"); if (!next) break;
      res = await fetch(resolve(next, res.url || MELI_POC_BASE + "/"), { headers: { Cookie: jar.header() }, redirect: "manual" });
      jar.applyResponse(res); continue;
    }
    if (res.status === 200) {
      html = await res.text();
      if (isLogin(html)) break;
      const a = formAction(html); if (!a) break;
      res = await fetch(resolve(dec(a), res.url || MELI_POC_BASE + "/"), { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: jar.header() }, body: new URLSearchParams(hidden(html)), redirect: "manual" });
      jar.applyResponse(res); html = ""; continue;
    }
    break;
  }
  if (!html && res.status === 200) html = await res.text();
  if (!isLogin(html)) throw new Error(`POC login: pagina di login non raggiunta (status ${res.status}, url ${res.url})`);
  const pageUrl = res.url || MELI_POC_BASE + "/";
  const fa = formAction(html); if (!fa) throw new Error("POC login: form non trovato");
  const action = resolve(dec(fa), pageUrl);
  const hi = hidden(html);
  let body: URLSearchParams;
  if ("__RequestVerificationToken" in hi) {
    const ret = hi["ReturnUrl"] ?? (() => { try { return new URL(pageUrl).searchParams.get("ReturnUrl") || ""; } catch { return ""; } })();
    body = new URLSearchParams({ ...hi, Username: username, Password: password, ReturnUrl: ret });
  } else body = new URLSearchParams({ ...hi, username, password });
  res = await fetch(action, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: jar.header() }, body, redirect: "manual" });
  jar.applyResponse(res);
  if (res.status !== 302 && res.status !== 200) throw new Error(`POC login: credenziali rifiutate (status ${res.status})`);
  for (let hops = 0; hops < 15; hops++) {
    if ([301, 302, 303].includes(res.status)) {
      const next = res.headers.get("location"); if (!next) break;
      res = await fetch(resolve(next, res.url || action), { headers: { Cookie: jar.header() }, redirect: "manual" });
      jar.applyResponse(res); continue;
    }
    if (res.status === 200) {
      const h = await res.text(); const a = formAction(h);
      if (!isLogin(h) && a) {
        res = await fetch(resolve(dec(a), res.url || MELI_POC_BASE + "/"), { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: jar.header() }, body: new URLSearchParams(hidden(h)), redirect: "manual" });
        jar.applyResponse(res); continue;
      }
    }
    break;
  }
  const me = await fetch(`${MELI_POC_BASE}/api/me`, { headers: { Cookie: jar.header() } });
  if (!me.ok) throw new Error(`POC login: sessione non ottenuta (status ${me.status})`);
  return jar;
}

async function poster(u: string, p: string) {
  let lastErr: unknown;
  for (let t = 0; t < 3; t++) {
    try {
      const jar = await pocLogin(u, p);
      return async (path: string, body: unknown) => {
        const r = await fetch(MELI_POC_BASE + path, { method: "POST", headers: { "Content-Type": "application/json", Cookie: jar.header() }, body: JSON.stringify(body) });
        const tx = await r.text();
        if (!r.ok) throw new Error(`${path} ${r.status}: ${tx.slice(0, 300)}`);
        return JSON.parse(tx);
      };
    } catch (e) { lastErr = e; await new Promise((r) => setTimeout(r, 3000)); }
  }
  throw lastErr;
}

const isoDay = (d: Date) => d.toISOString().slice(0, 10);
const oggiRoma = () => new Date().toLocaleDateString("sv-SE", { timeZone: "Europe/Rome" });
const RIGHE_PER_PAGINA = 1000;
const BUDGET_MS = 95000;
// Due passate: prima le righe con impegnato, poi quelle con prenotato (ancora in tenuta).
const FASI: Record<string, { campo: string; next: string }> = {
  imp: { campo: "QTA_IMPEGNATO_CALC", next: "pren" },
  pren: { campo: "QTA_PRENOTATO_CALC", next: "fatto" },
};
type Tit = Record<string, { ti: string; au: string; ec: string; ed: string; svc: string; svd: string; rec: string; red: string; dp: string | null; c: number; v: number; r: number; cl: string[]; po: string | null }>;
type Agg = Record<string, { td: string; ec: string; ed: string; sc: string; ci: number; vi: number; cp: number; vp: number; ri: number; rp: number }>;

// Coda delle righe pronte a partire (docs/sql/2026-12-10-evasioni-coda.sql): un giro all'ora, a pezzi (job evasioni-coda
// ogni 3 minuti). Prima si rileggono le righe in coda stato per stato (il portale ignora i filtri "set": uno stato per volta),
// poi le righe che non erano più in coda si cercano per numero d'ordine (nOrdini) per sapere se sono state spedite.
const CODA_FASI: Record<string, unknown>[] = [
  { STATUS_CONSEGNA: { filterType: "text", type: "equals", filter: "1-Inserito" } },
  { STATUS_CONSEGNA: { filterType: "text", type: "equals", filter: "2-Pianificato" } },
  { STATUS_CONSEGNA: { filterType: "text", type: "equals", filter: "3-Completo" } },
  { STATUS_CONSEGNA: { filterType: "text", type: "equals", filter: "4-Pallettizzato" } },
  { STATUS_CONSEGNA: { filterType: "text", type: "equals", filter: "0-In trasmissione" }, QTA_IMPEGNATO_CALC: { filterType: "number", type: "greaterThan", filter: 0 } },
];
// deno-lint-ignore no-explicit-any
async function giroCoda(sb: any, cred: { username: string; password: string }, t0: number) {
  const ora = Number(new Date().toLocaleString("en-GB", { timeZone: "Europe/Rome", hour: "2-digit", hour12: false }));
  let { data: g } = await sb.from("msg_evasioni_giro").select("*").order("id", { ascending: false }).limit(1).maybeSingle();
  // Giro rimasto a metà da più di 2 ore: si chiude e se ne fa uno nuovo
  if (g && !g.fine && Date.now() - new Date(g.inizio).getTime() > 2 * 3600000) {
    await sb.from("msg_evasioni_giro").update({ fine: new Date().toISOString(), errore: g.errore || "interrotto" }).eq("id", g.id);
    g = { ...g, fine: new Date().toISOString() };
  }
  if (!g || g.fine) {
    if (g && Date.now() - new Date(g.inizio).getTime() < 55 * 60000) return { ok: true, attesa: true };
    if (ora < 6 || ora > 21) return { ok: true, fuori_orario: true };
    const { data: nuovo, error } = await sb.from("msg_evasioni_giro").insert({}).select().single();
    if (error) throw new Error("msg_evasioni_giro: " + error.message);
    g = nuovo;
  }
  const post = await poster(cred.username, cred.password);
  const giorno = oggiRoma();
  const da = new Date(new Date(giorno + "T12:00:00Z").getTime() - 365 * 86400000).toISOString().slice(0, 10);
  const win = { DATA_E_ORA: { filterType: "date", type: "inRange", dateFrom: da + " 00:00:00", dateTo: giorno + " 23:59:59" } };
  const sort = [{ colId: "CHIAVE_ORDINE_VENDITA", sort: "asc" }];
  let fase: number = g.fase, row: number = g.next_row, letti: number = g.letti, usciti: number = g.usciti, fine: string | null = null;
  while (fase < CODA_FASI.length && Date.now() - t0 < BUDGET_MS) {
    const d = await post("/api/dettaglio", {
      nOrdini: [], allSelected: true, excludedNOrdini: [], filterModel: { ...win, ...CODA_FASI[fase] },
      searchMode: false, periodPreset: "all", pubPreset: "all", startRow: row, endRow: row + RIGHE_PER_PAGINA, sortModel: sort,
    });
    const righe: Record<string, unknown>[] = d.rows || [];
    const viste = righe.filter((r) => r.CHIAVE_ORDINE_VENDITA && r.N_ORDINE).map((r) => {
      const td = String(r.TIPO_DOCUMENTO_LABEL || "");
      return {
        chiave: r.CHIAVE_ORDINE_VENDITA, n_ordine: String(r.N_ORDINE), stato: String(r.STATUS_CONSEGNA || ""),
        tipo: /novit/i.test(td) ? "Novità" : "Rifornimento", editore_cod: String(r.EDITORE_COD || ""), editore_des: String(r.EDITORE_DES || "").trim(),
        cliente: String(r.DEST_MERCI_COD || "").trim(), ean: String(r.EAN13 || ""),
        copie: Number(r.QTA_IMPEGNATO_CALC) || Number(r.COPIE) || 0, prezzo: Number(r.PREZZO_ATTUALE) || 0,
      };
    });
    if (viste.length) {
      const { error } = await sb.rpc("msg_evasioni_coda_viste", { p_giro: g.id, p_righe: viste });
      if (error) throw new Error("msg_evasioni_coda_viste: " + error.message);
    }
    letti += viste.length;
    row += righe.length;
    const lastRow = typeof d.lastRow === "number" && d.lastRow >= 0 ? d.lastRow : null;
    if (righe.length < RIGHE_PER_PAGINA || (lastRow !== null && row >= lastRow)) { fase++; row = 0; }
  }
  // Verifica: righe ancora aperte che in questo giro non erano in coda, cercate per numero d'ordine (50 ordini per volta)
  while (fase >= CODA_FASI.length && Date.now() - t0 < BUDGET_MS) {
    const { data: manc, error: em } = await sb.from("msg_evasioni_coda").select("chiave,n_ordine").is("uscita", null).lt("giro", g.id).limit(1000);
    if (em) throw new Error("msg_evasioni_coda: " + em.message);
    if (!manc?.length) { fine = new Date().toISOString(); break; }
    const ordini = [...new Set(manc.map((m: { n_ordine: string }) => m.n_ordine))].slice(0, 50) as string[];
    const chiavi = manc.filter((m: { n_ordine: string }) => ordini.includes(m.n_ordine)).map((m: { chiave: number }) => m.chiave);
    const cerco = new Set(chiavi.map(String));
    const trovate: { chiave: unknown; stato: string; evaso: number }[] = [];
    for (let s = 0; s < 50000; s += RIGHE_PER_PAGINA) {
      const d = await post("/api/dettaglio", {
        nOrdini: ordini, allSelected: false, excludedNOrdini: [], filterModel: win,
        searchMode: false, periodPreset: "all", pubPreset: "all", startRow: s, endRow: s + RIGHE_PER_PAGINA, sortModel: sort,
      });
      const righe: Record<string, unknown>[] = d.rows || [];
      for (const r of righe) {
        if (cerco.has(String(r.CHIAVE_ORDINE_VENDITA))) trovate.push({ chiave: r.CHIAVE_ORDINE_VENDITA, stato: String(r.STATUS_CONSEGNA || ""), evaso: Number(r.QTA_EVASO) || 0 });
      }
      if (righe.length < RIGHE_PER_PAGINA) break;
    }
    const { error } = await sb.rpc("msg_evasioni_coda_esiti", { p_giro: g.id, p_righe: trovate, p_chiavi: chiavi });
    if (error) throw new Error("msg_evasioni_coda_esiti: " + error.message);
    usciti += trovate.filter((t) => !/^[0-4]-/.test(t.stato)).length;
  }
  await sb.from("msg_evasioni_giro").update({ fase, next_row: row, letti, usciti, fine, errore: null }).eq("id", g.id);
  return { ok: true, giro: g.id, fase, letti, usciti, finito: !!fine };
}

// Fornito per data del DDT (docs/sql/2026-12-10-fornito-ddt.sql): un giro all'ora, a pezzi (job fornito-ddt ogni 3 minuti).
// Righe con copie evase degli ultimi 100 giorni ordinate per DOCUMENTI_USCITA dal più recente ("numero DDT / riga - gg/mm/aaaa",
// più DDT separati da " · ", il più recente per primo): si legge finché la data del DDT è prima del limite del giro.
// Il portale riceve i DDT di un giorno nei giorni successivi (prova del 10/12: il 7/12 cresceva ancora): si rileggono 7 giorni.
const dataDdt = (s: string) => {
  const m = s.split(" · ")[0].match(/(\d{2})\/(\d{2})\/(\d{4})\s*$/);
  return m ? `${m[3]}-${m[2]}-${m[1]}` : null;
};
// deno-lint-ignore no-explicit-any
async function giroDdt(sb: any, cred: { username: string; password: string }, t0: number, giorniDdt: number | null) {
  const ora = Number(new Date().toLocaleString("en-GB", { timeZone: "Europe/Rome", hour: "2-digit", hour12: false }));
  const giorno = oggiRoma();
  let { data: g } = await sb.from("msg_fornito_ddt_giro").select("*").order("id", { ascending: false }).limit(1).maybeSingle();
  // Giro rimasto a metà da più di 3 ore: si chiude e se ne fa uno nuovo
  if (g && !g.fine && Date.now() - new Date(g.inizio).getTime() > 3 * 3600000) {
    await sb.from("msg_fornito_ddt_giro").update({ fine: new Date().toISOString(), errore: g.errore || "interrotto" }).eq("id", g.id);
    g = { ...g, fine: new Date().toISOString() };
  }
  if (!g || g.fine) {
    if (!giorniDdt && g && Date.now() - new Date(g.inizio).getTime() < 55 * 60000) return { ok: true, attesa: true };
    if (!giorniDdt && (ora < 6 || ora > 22)) return { ok: true, fuori_orario: true };
    const limite = new Date(new Date(giorno + "T12:00:00Z").getTime() - (giorniDdt || 7) * 86400000).toISOString().slice(0, 10);
    const { data: nuovo, error } = await sb.from("msg_fornito_ddt_giro").insert({ limite }).select().single();
    if (error) throw new Error("msg_fornito_ddt_giro: " + error.message);
    g = nuovo;
  }
  const post = await poster(cred.username, cred.password);
  const da = new Date(new Date(giorno + "T12:00:00Z").getTime() - 100 * 86400000).toISOString().slice(0, 10);
  const filterModel = {
    DATA_E_ORA: { filterType: "date", type: "inRange", dateFrom: da + " 00:00:00", dateTo: giorno + " 23:59:59" },
    QTA_EVASO: { filterType: "number", type: "greaterThan", filter: 0 },
  };
  let row: number = g.next_row, letti: number = g.letti, senza: number = g.senza_ddt, ultima: string | null = g.ultima_data, fine = false;
  while (!fine && Date.now() - t0 < BUDGET_MS) {
    const d = await post("/api/dettaglio", {
      nOrdini: [], allSelected: true, excludedNOrdini: [], filterModel,
      searchMode: false, periodPreset: "all", pubPreset: "all", startRow: row, endRow: row + RIGHE_PER_PAGINA,
      sortModel: [{ colId: "DOCUMENTI_USCITA", sort: "desc" }],
    });
    const righe: Record<string, unknown>[] = d.rows || [];
    const viste = [];
    for (const r of righe) {
      const doc = String(r.DOCUMENTI_USCITA || ""), data = dataDdt(doc);
      if (!data) { senza++; continue; }
      if (data < g.limite) { fine = true; break; }
      ultima = data;
      const copie = Number(r.QTA_EVASO) || 0, td = String(r.TIPO_DOCUMENTO_LABEL || "");
      if (!r.CHIAVE_ORDINE_VENDITA || copie <= 0) continue;
      viste.push({
        chiave: r.CHIAVE_ORDINE_VENDITA, data, ddt: doc.split(" · ")[0].split(" - ")[0].trim(),
        tipo: /novit/i.test(td) ? "Novità" : "Rifornimento", editore_cod: String(r.EDITORE_COD || ""), editore_des: String(r.EDITORE_DES || "").trim(),
        cliente: String(r.DEST_MERCI_COD || "").trim(), copie, valore: Math.round(copie * (Number(r.PREZZO_ATTUALE) || 0) * 100) / 100,
      });
    }
    if (viste.length) {
      const { error } = await sb.rpc("msg_fornito_ddt_viste", { p_giro: g.id, p_righe: viste });
      if (error) throw new Error("msg_fornito_ddt_viste: " + error.message);
    }
    letti += viste.length;
    row += righe.length;
    if (righe.length < RIGHE_PER_PAGINA) fine = true;
  }
  await sb.from("msg_fornito_ddt_giro").update({ next_row: row, letti, senza_ddt: senza, ultima_data: ultima, errore: null }).eq("id", g.id);
  if (fine) {
    const { error } = await sb.rpc("msg_fornito_ddt_chiudi", { p_giro: g.id });
    if (error) throw new Error("msg_fornito_ddt_chiudi: " + error.message);
  }
  return { ok: true, giro: g.id, limite: g.limite, next_row: row, letti, senza_ddt: senza, ultima_data: ultima, finito: fine };
}

Deno.serve(async (req) => {
  const t0 = Date.now();
  try {
    const sb = admin();
    const key = req.headers.get("x-cron-key") || "";
    const { data: sec } = await sb.from("app_secrets").select("value").eq("name", "impegnato_cron").maybeSingle();
    if (!sec?.value || key !== sec.value) return json({ error: "non autorizzato" }, 401);
    const body = await req.json().catch(() => ({}));
    const giorni = Number(body.giorni) > 0 ? Number(body.giorni) : 100;
    const dal = new Date(Date.now() - giorni * 86400000);
    const fm = (extra: Record<string, unknown> = {}) => ({
      DATA_E_ORA: { filterType: "date", type: "inRange", dateFrom: isoDay(dal) + " 00:00:00", dateTo: isoDay(new Date()) + " 23:59:59" },
      ...extra,
    });
    const oggi = body.data || oggiRoma();

    const { data: cred } = await sb.from("meli_shared_credentials").select("username,password").limit(1).maybeSingle();
    if (!cred?.username) return json({ error: "utenza condivisa mancante" }, 500);

    // Foto dei totali del portafoglio (job pg_cron portafoglio-foto, ogni 15 minuti di giorno; docs/sql/2026-12-10-fornito-oggi.sql):
    // evaso e fornito lordo delle righe con copie evase, ordini arrivati oggi. Finestra ordini fissa per tutta la giornata
    // (l'anno prima di oggi), così la differenza tra due foto dello stesso giorno è il fornito nel frattempo.
    if (body.foto) {
      // Errori della foto: solo nella risposta, senza toccare lo stato del giro dell'impegnato
      try {
        const giorno = oggiRoma();
        // Un anno di ordini (dal 10/12/2026, prima 100 giorni): anche un ordine vecchio evaso oggi entra nel conto
        const da = new Date(new Date(giorno + "T12:00:00Z").getTime() - 365 * 86400000).toISOString().slice(0, 10);
        const fin = { DATA_E_ORA: { filterType: "date", type: "inRange", dateFrom: da + " 00:00:00", dateTo: giorno + " 23:59:59" } };
        const postFoto = await poster(cred.username, cred.password);
        const tot = (filterModel: Record<string, unknown>) =>
          postFoto("/api/riepilogo-totali", { filterModel, periodPreset: "all", pubPreset: "all", searchMode: false })
            .then((r: { totals?: Record<string, unknown> }) => r.totals || {});
        const [tutti, evaso, entrati] = await Promise.all([
          tot(fin),
          tot({ ...fin, QTA_EVASO: { filterType: "number", type: "greaterThan", filter: 0 } }),
          tot({ DATA_E_ORA: { filterType: "date", type: "inRange", dateFrom: giorno + " 00:00:00", dateTo: giorno + " 23:59:59" } }),
        ]);
        const { error } = await sb.rpc("msg_portafoglio_foto_salva", { p_data: giorno, p_dal: da, p_tutti: tutti, p_evaso: evaso, p_oggi: entrati });
        if (error) throw new Error("msg_portafoglio_foto_salva: " + error.message);
        return json({ ok: true, foto: { evaso: evaso.EVASO_TOT, valore: evaso.VAL_FR_LORDO_DEF_TOT, ordini_oggi: entrati.ORDINI } });
      } catch (e) {
        return json({ error: "foto: " + (e as Error).message }, 502);
      }
    }

    if (body.coda) {
      try {
        return json(await giroCoda(sb, cred, t0));
      } catch (e) {
        const msg = (e as Error).message;
        try {
          const { data: g } = await sb.from("msg_evasioni_giro").select("id").is("fine", null).order("id", { ascending: false }).limit(1).maybeSingle();
          if (g) await sb.from("msg_evasioni_giro").update({ errore: msg.slice(0, 1000) }).eq("id", g.id);
        } catch (_e) { /* niente */ }
        return json({ error: "coda: " + msg }, 502);
      }
    }

    if (body.ddt) {
      try {
        return json(await giroDdt(sb, cred, t0, Number(body.giorni_ddt) > 0 ? Number(body.giorni_ddt) : null));
      } catch (e) {
        const msg = (e as Error).message;
        try {
          const { data: g } = await sb.from("msg_fornito_ddt_giro").select("id").is("fine", null).order("id", { ascending: false }).limit(1).maybeSingle();
          if (g) await sb.from("msg_fornito_ddt_giro").update({ errore: msg.slice(0, 1000) }).eq("id", g.id);
        } catch (_e) { /* niente */ }
        return json({ error: "ddt: " + msg }, 502);
      }
    }

    if (body.probe) {
      const post = await poster(cred.username, cred.password);
      const out: unknown[] = [];
      for (const p of body.probe) {
        const b = JSON.parse(JSON.stringify(p.body || {}).replaceAll('"__FM__"', JSON.stringify(fm())));
        try { out.push(await post(p.path, b)); } catch (e) { out.push("ERR " + (e as Error).message); }
      }
      return json(out);
    }

    // Stato del giro di oggi: se è già chiuso non si rifà nulla (il dato resta fisso per la giornata).
    let { data: st } = await sb.from("msg_impegnato_stato").select("*").eq("data", oggi).maybeSingle();
    if (st?.fase === "fatto" && !body.forza) return json({ ok: true, gia_fatto: true });
    if (!st || body.forza) {
      st = { data: oggi, fase: "imp", next_row: 0, agg: {}, tit: {}, giorni, errore: null, iniziato: new Date().toISOString() };
      await sb.from("msg_impegnato_stato").upsert(st);
      // Dettaglio: via quello di oggi (giro rifatto) e quelli più vecchi di ieri
      const ieri = new Date(new Date(oggi + "T12:00:00Z").getTime() - 86400000).toISOString().slice(0, 10);
      await sb.from("msg_impegnato_righe").delete().or(`data.eq.${oggi},data.lt.${ieri}`);
    }
    const post = await poster(cred.username, cred.password);

    const agg: Agg = st.agg || {};
    const tit: Tit = st.tit || {};
    let fase: string = st.fase;
    let row: number = st.next_row || 0;
    let pagine = 0;
    // Dettaglio delle righe lette in questa chiamata, sommate (si salva a fine chiamata)
    const det: Record<string, { fase: string; tipo: string; editore_cod: string; stato_consegna: string; ean: string; cliente: string; copie: number; valore: number }> = {};
    while (fase !== "fatto" && Date.now() - t0 < BUDGET_MS) {
      const campo = FASI[fase].campo;
      const d = await post("/api/dettaglio", {
        nOrdini: [], allSelected: true, excludedNOrdini: [],
        filterModel: fm({ [campo]: { filterType: "number", type: "greaterThan", filter: 0 } }),
        searchMode: false, periodPreset: "all", pubPreset: "all",
        startRow: row, endRow: row + RIGHE_PER_PAGINA, sortModel: [{ colId: "CHIAVE_ORDINE_VENDITA", sort: "asc" }],
      });
      const righe: Record<string, unknown>[] = d.rows || [];
      for (const r of righe) {
        const q = Number(r[campo]) || 0;
        if (q <= 0) continue;
        const td = String(r.TIPO_DOCUMENTO_LABEL || "?");
        const ec = String(r.EDITORE_COD || "?");
        // Stato di avanzamento dell'ordine (0-In trasmissione … 4-Pallettizzato, 5-Spedito …)
        const sc = String(r.STATUS_CONSEGNA || "?");
        const k = td + "|" + ec + "|" + sc;
        const a = agg[k] || (agg[k] = { td, ec, sc, ed: String(r.EDITORE_DES || "").trim(), ci: 0, vi: 0, cp: 0, vp: 0, ri: 0, rp: 0 });
        const v = q * (Number(r.PREZZO_ATTUALE) || 0);
        {
          const ean = String(r.EAN13 || ""), cli = String(r.DEST_MERCI_COD || "").trim();
          const kd = fase + "|" + k + "|" + ean + "|" + cli;
          const x = det[kd] || (det[kd] = { fase, tipo: /novit/i.test(td) ? "Novità" : "Rifornimento", editore_cod: ec, stato_consegna: sc, ean, cliente: cli, copie: 0, valore: 0 });
          x.copie += q; x.valore += v;
        }
        if (fase === "imp") { a.ci += q; a.vi += v; a.ri++; } else {
          a.cp += q; a.vp += v; a.rp++;
          // Prenotato titolo per titolo, con lo stato del titolo (vendita e risposta editore)
          const ean = String(r.EAN13 || "");
          if (ean) {
            const t = tit[ean] || (tit[ean] = {
              ti: String(r.TITOLO || ""), au: String(r.AUTORE || ""), ec, ed: String(r.EDITORE_DES || "").trim(),
              svc: String(r.STATO_VENDITA_COD ?? ""), svd: String(r.STATO_VENDITA_DES || ""), rec: String(r.RISPOSTA_EDITORE_COD ?? ""), red: String(r.RISPOSTA_EDITORE_DES || ""),
              dp: r.DATA_PUBBLICAZIONE ? String(r.DATA_PUBBLICAZIONE) : null, c: 0, v: 0, r: 0, cl: [], po: null,
            });
            t.c += q; t.v += v; t.r++;
            const cli = String(r.DEST_MERCI_COD || "");
            if (cli && !t.cl.includes(cli) && t.cl.length < 500) t.cl.push(cli);
            const dc = r.DATA_CREAZIONE ? String(r.DATA_CREAZIONE) : null;
            if (dc && (!t.po || dc < t.po)) t.po = dc;
          }
        }
      }
      row += righe.length;
      pagine++;
      const lastRow = typeof d.lastRow === "number" && d.lastRow >= 0 ? d.lastRow : null;
      if (righe.length < RIGHE_PER_PAGINA || (lastRow !== null && row >= lastRow)) { fase = FASI[fase].next; row = 0; }
    }

    // Dettaglio di questa chiamata (se la tabella non c'è ancora, si va avanti senza)
    const salvaDettaglio = async () => {
      const dr = Object.values(det).map((x) => ({ data: oggi, ...x, valore: Math.round(x.valore * 100) / 100 }));
      for (let i = 0; i < dr.length; i += 1000) {
        const { error } = await sb.from("msg_impegnato_righe").insert(dr.slice(i, i + 1000));
        if (error) { console.warn("insert msg_impegnato_righe: " + error.message); break; }
      }
    };

    if (fase === "fatto") {
      let tot: unknown = null;
      try { tot = await post("/api/riepilogo-totali", { filterModel: fm(), periodPreset: "all", pubPreset: "all", searchMode: false }); } catch (_e) { /* solo controllo */ }
      const righe = Object.values(agg).map((a) => ({
        data: oggi,
        tipo: /novit/i.test(a.td) ? "Novità" : "Rifornimento",
        tipo_documento: a.td, editore_cod: a.ec, editore_des: a.ed, stato_consegna: a.sc,
        copie_impegnato: a.ci, valore_impegnato: Math.round(a.vi * 100) / 100,
        copie_prenotato: a.cp, valore_prenotato: Math.round(a.vp * 100) / 100,
        righe_impegnato: a.ri, righe_prenotato: a.rp,
      }));
      await sb.from("msg_impegnato").delete().eq("data", oggi);
      for (let i = 0; i < righe.length; i += 500) {
        const { error } = await sb.from("msg_impegnato").insert(righe.slice(i, i + 500));
        if (error) throw new Error("insert msg_impegnato: " + error.message);
      }
      const tr = Object.entries(tit).map(([ean, t]) => ({
        data: oggi, ean, titolo: t.ti, autore: t.au, editore_cod: t.ec, editore_des: t.ed,
        stato_vendita_cod: t.svc, stato_vendita_des: t.svd, risposta_editore_cod: t.rec, risposta_editore_des: t.red,
        data_pubblicazione: t.dp, copie_prenotato: t.c, valore_prenotato: Math.round(t.v * 100) / 100, righe: t.r, clienti: t.cl.length, primo_ordine: t.po,
      }));
      await sb.from("msg_prenotato_titoli").delete().eq("data", oggi);
      for (let i = 0; i < tr.length; i += 500) {
        const { error } = await sb.from("msg_prenotato_titoli").insert(tr.slice(i, i + 500));
        if (error) throw new Error("insert msg_prenotato_titoli: " + error.message);
      }
      await salvaDettaglio();
      await sb.from("msg_impegnato_stato").upsert({ data: oggi, fase, next_row: 0, agg: {}, tit: {}, giorni, totali_portale: tot, errore: null, finito: new Date().toISOString() });
      return json({ ok: true, fatto: true, gruppi: righe.length, titoli_prenotati: tr.length, pagine });
    }
    await sb.from("msg_impegnato_stato").upsert({ data: oggi, fase, next_row: row, agg, tit, giorni, errore: null });
    await salvaDettaglio();
    return json({ ok: true, fase, next_row: row, pagine });
  } catch (e) {
    const msg = (e as Error).message;
    try { await admin().from("msg_impegnato_stato").update({ errore: msg.slice(0, 1000) }).eq("data", oggiRoma()); } catch (_e) { /* niente */ }
    return json({ error: msg }, 502);
  }
});
