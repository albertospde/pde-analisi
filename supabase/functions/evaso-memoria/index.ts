// evaso-memoria (PDE Analisi): evaso per data del documento Messaggerie, con memoria riga per riga.
// Il portale ordini dà per ogni riga il totale evaso e i documenti (N_DATA_DOC_USCITA_LISTA = "numero - gg/mm/aaaa", uno per
// riga di testo, dal più vecchio): numero e data sono quelli del file PPSVMAGG. Se una riga è evasa in più volte,
// msg_evaso_viste registra in msg_evaso_mov solo le copie in più rispetto all'ultima lettura.
// v2: due passate. 'doc': righe per numero di documento dal più recente, finché la data è nel limite. 'ddt': righe per DDT dal
// più recente, per quelle senza documento e quelle con più documenti (nella prima passata sono ordinate sul più vecchio).
// v3: di giorno solo la passata 'doc' sui documenti di oggi, partendo da dove finiscono quelli con lettere (offset_doc del giro
// prima); la passata 'ddt' si aggiunge nel primo giro del giorno (che rilegge anche i giorni prima) e dalle 19.
// I numeri di documento ripartono a gennaio e in cima restano quelli vecchi: a gennaio e febbraio solo la passata 'ddt'.
// Lavora a pezzi (msg_evaso_giro), un giro all'ora, nessun giro nuovo dalle 22.
// { giorni: N } apre subito un giro di N giorni. Header x-cron-key = app_secrets.impegnato_cron. Login da impegnato-sync.
import { createClient } from "jsr:@supabase/supabase-js@2";

const BASE = "https://poc.messaggerielibri.it";
const json = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { "Content-Type": "application/json" } });

class CookieJar {
  private c = new Map<string, string>();
  applyResponse(res: Response) {
    for (const sc of res.headers.getSetCookie()) {
      const pair = sc.split(";")[0], i = pair.indexOf("=");
      if (i > -1) { const n = pair.slice(0, i).trim(); if (n) this.c.set(n, pair.slice(i + 1).trim()); }
    }
  }
  header() { return [...this.c].map(([k, v]) => `${k}=${v}`).join("; "); }
}
const dec = (s: string) => s.replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'");
const attr = (tag: string, n: string) => { const m = tag.match(new RegExp(n + "\\s*=\\s*['\"]([^'\"]*)['\"]", "i")); return m ? m[1] : null; };
const isLogin = (h: string) => /<input[^>]*type\s*=\s*['"]password['"]/i.test(h) || /<input[^>]*name\s*=\s*['"]Username['"]/i.test(h);
const formAction = (h: string) => { const m = h.match(/<form[^>]*action\s*=\s*['"]([^'"]+)['"]/i); return m ? m[1] : null; };
const hidden = (h: string) => {
  const o: Record<string, string> = {};
  for (const t of h.match(/<input[^>]*>/gi) || []) { if (!/type\s*=\s*['"]hidden['"]/i.test(t)) continue; const n = attr(t, "name"); if (n) o[n] = dec(attr(t, "value") ?? ""); }
  return o;
};
const resolve = (raw: string, base: string) => raw.startsWith("/") ? new URL(raw, base).toString() : raw;

async function login(username: string, password: string) {
  const jar = new CookieJar();
  const get = async (u: string) => { const r = await fetch(u, { headers: { Cookie: jar.header() }, redirect: "manual" }); jar.applyResponse(r); return r; };
  const form = async (u: string, b: Record<string, string>) => {
    const r = await fetch(u, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: jar.header() }, body: new URLSearchParams(b), redirect: "manual" });
    jar.applyResponse(r); return r;
  };
  let res = await get(`${BASE}/auth/saml/login`), html = "";
  for (let k = 0; k < 25; k++) {
    if ([301, 302, 303].includes(res.status)) { const n = res.headers.get("location"); if (!n) break; res = await get(resolve(n, res.url || BASE + "/")); continue; }
    if (res.status !== 200) break;
    html = await res.text();
    if (isLogin(html)) break;
    const a = formAction(html); if (!a) break;
    res = await form(resolve(dec(a), res.url || BASE + "/"), hidden(html)); html = "";
  }
  if (!isLogin(html)) throw new Error(`login: pagina non raggiunta (status ${res.status})`);
  const pagina = res.url || BASE + "/", fa = formAction(html);
  if (!fa) throw new Error("login: form non trovato");
  const azione = resolve(dec(fa), pagina), hi = hidden(html);
  res = await form(azione, "__RequestVerificationToken" in hi
    ? { ...hi, Username: username, Password: password, ReturnUrl: hi.ReturnUrl ?? new URL(pagina).searchParams.get("ReturnUrl") ?? "" } : { ...hi, username, password });
  if (res.status !== 302 && res.status !== 200) throw new Error(`login: rifiutato (status ${res.status})`);
  for (let k = 0; k < 15; k++) {
    if ([301, 302, 303].includes(res.status)) { const n = res.headers.get("location"); if (!n) break; res = await get(resolve(n, res.url || azione)); continue; }
    if (res.status === 200) { const h = await res.text(), a = formAction(h); if (!isLogin(h) && a) { res = await form(resolve(dec(a), res.url || BASE + "/"), hidden(h)); continue; } }
    break;
  }
  const me = await get(`${BASE}/api/me`);
  if (!me.ok) throw new Error(`login: sessione non ottenuta (status ${me.status})`);
  return async (path: string, body: unknown) => {
    const r = await fetch(BASE + path, { method: "POST", headers: { "Content-Type": "application/json", Cookie: jar.header() }, body: JSON.stringify(body) });
    const t = await r.text();
    if (!r.ok) throw new Error(`${path} ${r.status}: ${t.slice(0, 300)}`);
    return JSON.parse(t);
  };
}

// PAGINE_VUOTE: i documenti di un giorno non hanno numeri tutti vicini (il 16/12 un salto di 5.900 righe)
const PAGINA = 1000, BUDGET_MS = 95000, PAGINE_VUOTE = 7;
const giornoRoma = (d: Date) => d.toLocaleDateString("sv-SE", { timeZone: "Europe/Rome" });
const meno = (iso: string, g: number) => new Date(new Date(iso + "T12:00:00Z").getTime() - g * 86400000).toISOString().slice(0, 10);
// Tutti i documenti di una lista (si scarta il segnaposto 01/01/1900); l'ultimo per data è quello delle copie più recenti
const documenti = (s: string) => [...s.matchAll(/(\S+)\s+-\s+(\d{2})\/(\d{2})\/(\d{4})/g)].map((m) => ({ num: m[1], data: `${m[4]}-${m[3]}-${m[2]}` })).filter((x) => x.data > "2000");
const ultimo = (l: { num: string; data: string }[]) => l.reduce<{ num: string; data: string } | null>((a, x) => !a || x.data >= a.data ? x : a, null);

Deno.serve(async (req) => {
  const t0 = Date.now();
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  // deno-lint-ignore no-explicit-any
  let g: any = null;
  try {
    const { data: sec } = await sb.from("app_secrets").select("value").eq("name", "impegnato_cron").maybeSingle();
    if (!sec?.value || req.headers.get("x-cron-key") !== sec.value) return json({ error: "non autorizzato" }, 401);
    const body = await req.json().catch(() => ({}));
    const chiesti = Number(body.giorni) > 0 ? Number(body.giorni) : null, giorno = giornoRoma(new Date());
    ({ data: g } = await sb.from("msg_evaso_giro").select("*").order("id", { ascending: false }).limit(1).maybeSingle());
    if (g && !g.fine && Date.now() - new Date(g.inizio).getTime() > 3 * 3600000) {
      await sb.from("msg_evaso_giro").update({ fine: new Date().toISOString(), errore: g.errore || "interrotto" }).eq("id", g.id);
      g = { ...g, fine: "si" };
    }
    if (!g || g.fine) {
      if (!chiesti && g && Date.now() - new Date(g.inizio).getTime() < 55 * 60000) return json({ ok: true, attesa: true });
      const ora = Number(new Date().toLocaleString("en-GB", { timeZone: "Europe/Rome", hour: "2-digit", hour12: false }));
      if (!chiesti && ora >= 22) return json({ ok: true, fuori_orario: true });
      const primoDelGiorno = !g || giornoRoma(new Date(g.inizio)) !== giorno, lunedi = new Date(giorno + "T12:00:00Z").getUTCDay() === 1;
      const inizioAnno = Number(giorno.slice(5, 7)) <= 2;
      const limite = meno(giorno, chiesti || (primoDelGiorno ? 3 : 0));
      // Senza passata 'ddt' limite_ddt è domani: nessuna riga entra per la data del DDT
      const conDdt = !!chiesti || primoDelGiorno || ora >= 19 || inizioAnno;
      const limite_ddt = meno(giorno, !conDdt ? -1 : chiesti || (primoDelGiorno || inizioAnno ? 4 : lunedi ? 3 : 1));
      const { data: prima } = await sb.from("msg_evaso_giro").select("*").is("errore", null).not("fine", "is", null).order("id", { ascending: false }).limit(1).maybeSingle();
      const da = !inizioAnno && prima?.offset_doc ? Math.max(0, prima.offset_doc - PAGINA) : 0;
      const { data: nuovo, error } = await sb.from("msg_evaso_giro").insert({ limite, limite_ddt, fase: inizioAnno ? "ddt" : "doc", next_row: da }).select().single();
      if (error) throw new Error("msg_evaso_giro: " + error.message);
      g = nuovo;
    }
    const { data: cred } = await sb.from("meli_shared_credentials").select("username,password").limit(1).maybeSingle();
    if (!cred?.username) throw new Error("utenza condivisa mancante");
    const post = await login(cred.username, cred.password);
    const filterModel = {
      DATA_E_ORA: { filterType: "date", type: "inRange", dateFrom: meno(giorno, 365) + " 00:00:00", dateTo: giorno + " 23:59:59" },
      QTA_EVASO: { filterType: "number", type: "greaterThan", filter: 0 },
    };
    let fase: string = g.fase, row: number = g.next_row, letti: number = g.letti, ultima: string | null = g.ultima_data;
    // Colonne di v3 (docs/sql/2026-12-17-evaso-estimatorio.sql): finché non ci sono si lavora senza
    const v3 = "offset_doc" in g, senzaDdt = g.limite_ddt > g.inizio.slice(0, 10);
    let vuote: number = g.vuote || 0, offset: number | null = g.offset_doc ?? null;
    while (fase !== "fatto" && Date.now() - t0 < BUDGET_MS) {
      const d = await post("/api/dettaglio", {
        nOrdini: [], allSelected: true, excludedNOrdini: [], filterModel, searchMode: false, periodPreset: "all", pubPreset: "all",
        startRow: row, endRow: row + PAGINA, sortModel: [{ colId: fase === "doc" ? "N_DATA_DOC_USCITA_LISTA" : "DOCUMENTI_USCITA", sort: "desc" }],
      });
      const righe: Record<string, unknown>[] = d.rows || [], viste = [];
      let numerati = 0, dentro = 0;
      for (const [i, r] of righe.entries()) {
        const ddtLista = String(r.DOCUMENTI_USCITA || ""), docLista = String(r.N_DATA_DOC_USCITA_LISTA || "").trim();
        const doc = documenti(docLista), ddt = ultimo(documenti(ddtLista)), u = ultimo(doc);
        // In cima all'ordine per documento ci sono pochi numeri con lettere (altri anni e tipi): non contano per fermarsi
        const guida = fase === "doc" ? (doc.length && /^\d+$/.test(doc[0].num) ? u!.data : null) : ddt?.data ?? null;
        if (guida && fase === "doc" && v3 && offset === null) offset = row + i;
        if (guida) { numerati++; if (guida >= (fase === "doc" ? g.limite : g.limite_ddt)) dentro++; }
        const recente = (u && u.data >= g.limite) || (ddt && ddt.data >= g.limite_ddt), evase = Number(r.QTA_EVASO) || 0;
        if (!recente || !r.CHIAVE_ORDINE_VENDITA || evase <= 0) continue;
        if (guida) ultima = guida;
        viste.push({
          chiave: r.CHIAVE_ORDINE_VENDITA, n_ordine: String(r.N_ORDINE || ""), ean: String(r.EAN13 || ""), tipo_doc: String(r.TIPO_DOCUMENTO_LABEL || "").split(" - ")[0].trim(),
          editore_cod: String(r.EDITORE_COD || ""), editore_des: String(r.EDITORE_DES || "").trim(), cliente: String(r.DEST_MERCI_COD || "").trim(), ordinate: Number(r.COPIE) || 0, evase,
          prezzo: Number(r.PREZZO_ATTUALE) || 0, stato: String(r.STATUS_CONSEGNA || ""), ddt_lista: ddtLista, doc_lista: docLista, doc: u?.num ?? null, data_doc: u?.data ?? null,
          data_ddt: ddt?.data ?? null, n_doc: doc.length,
        });
      }
      if (viste.length) {
        const { error } = await sb.rpc("msg_evaso_viste", { p_giro: g.id, p_righe: viste });
        if (error) throw new Error("msg_evaso_viste: " + error.message);
      }
      letti += viste.length; row += righe.length;
      vuote = numerati > 0 && dentro === 0 ? vuote + 1 : 0;
      if (righe.length < PAGINA || vuote >= (fase === "doc" && v3 ? PAGINE_VUOTE : 1)) { fase = fase === "doc" && !senzaDdt ? "ddt" : "fatto"; row = 0; vuote = 0; }
      await sb.from("msg_evaso_giro").update({ fase, next_row: row, letti, ultima_data: ultima, errore: null, ...(v3 ? { vuote, offset_doc: offset } : {}), ...(fase === "fatto" ? { fine: new Date().toISOString() } : {}) }).eq("id", g.id);
    }
    return json({ ok: true, giro: g.id, fase, next_row: row, letti, ultima_data: ultima });
  } catch (e) {
    const msg = String((e as Error).message || e);
    if (g?.id && !g.fine) await sb.from("msg_evaso_giro").update({ errore: msg.slice(0, 1000) }).eq("id", g.id);
    return json({ error: msg }, 502);
  }
});
