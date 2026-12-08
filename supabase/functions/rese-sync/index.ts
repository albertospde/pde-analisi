// rese-sync (PDE Analisi): legge da Messaggerie "Rese Digital" (la stessa pagina di BookUp → Autorizza rese,
// edge function rese-digital) tutte le rese ancora in lavorazione e le salva in msg_rese (una fotografia
// per rilevazione), con il dettaglio per editore in msg_rese_editori.
// Stati Messaggerie: 1 Aperta, 2 Congelata, 3 In approvazione, 4 Approvata, 5 Chiusa, 6 Accettata,
// 7 Lavorata, 8 Accreditata, 9 Scaduta, A Annullata, E Elaborata. In lavorazione = 1, 2, 3, 4, 6.
// Le lavorate (7) sono già passate dal magazzino e sono centinaia di pagine lentissime: non si leggono.
// Solo lettura (nessuna autorizzazione). Utenza di Rete RPPSV01 (meli_shared_credentials id "rppsv01").
// Chiamata da pg_cron con header x-cron-key = app_secrets.rese_cron. Lavora a pezzi: ogni chiamata
// riprende da msg_rese_stato finché la rilevazione è 'fatto'.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { DOMParser, type Element } from "jsr:@b-fuze/deno-dom@0.1.48";

const AUTH = "https://auth.messaggerielibri.it";
const WWW = "https://www.messaggerielibri.it";
const LISTA = "/servizi-alla-rete/gestione-rese/nuovo-processo-rese/";
const STATI_LAVORAZIONE = ["3", "4", "1", "2", "6"];
const json = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { "Content-Type": "application/json" } });
const admin = () => createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

// ---------- login Messaggerie (copiato da rese-digital) ----------
const dec = (s: string) => s.replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'");
class Jar {
  c = new Map<string, string>();
  apply(r: Response) { const h = r.headers as unknown as { getSetCookie?: () => string[] }; for (const sc of (h.getSetCookie ? h.getSetCookie() : [])) { const p = sc.split(";")[0]; const i = p.indexOf("="); if (i > 0) this.c.set(p.slice(0, i).trim(), p.slice(i + 1).trim()); } }
  h() { return [...this.c].map(([k, v]) => `${k}=${v}`).join("; "); }
}
async function login(user: string, pw: string) {
  const jar = new Jar();
  let r = await fetch(WWW, { headers: { Cookie: jar.h() } }); jar.apply(r);
  const h0 = await r.text();
  const t0 = h0.match(/name="__RequestVerificationToken"[^>]*value="([^"]+)"/); const uf = h0.match(/name="ufprt"[^>]*value="([^"]+)"/);
  if (!t0) throw new Error("MELI login: token home non trovato");
  const fd = new FormData(); fd.append("__RequestVerificationToken", t0[1]); if (uf) fd.append("ufprt", uf[1]);
  r = await fetch(WWW, { method: "POST", headers: { Cookie: jar.h() }, body: fd, redirect: "manual" }); jar.apply(r);
  let loc = r.headers.get("location"); if (!loc) throw new Error("MELI login: nessun redirect da ACCEDI"); if (loc.startsWith("/")) loc = AUTH + loc;
  r = await fetch(loc, { headers: { Cookie: jar.h() } }); jar.apply(r);
  const html = await r.text();
  const tk = html.match(/name="__RequestVerificationToken"[^>]*value="([^"]+)"/); const ru = html.match(/name="ReturnUrl"[^>]*value="([^"]*)"/);
  if (!tk) throw new Error("MELI login: token pagina di login non trovato");
  const returnUrl = ru ? dec(ru[1]) : new URL(loc).searchParams.get("ReturnUrl") || "";
  r = await fetch(`${AUTH}/Account/Login`, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: jar.h() }, body: new URLSearchParams({ Username: user, Password: pw, ReturnUrl: returnUrl, __RequestVerificationToken: tk[1] }), redirect: "manual" }); jar.apply(r);
  if (r.status !== 302) throw new Error(`MELI login: credenziali rifiutate (status ${r.status})`);
  loc = r.headers.get("location")!; if (loc.startsWith("/")) loc = AUTH + loc;
  r = await fetch(loc, { headers: { Cookie: jar.h() }, redirect: "manual" }); jar.apply(r);
  for (let i = 0; (r.status === 301 || r.status === 302) && i < 5; i++) { let n = r.headers.get("location"); if (!n) break; if (n.startsWith("/")) n = AUTH + n; r = await fetch(n, { headers: { Cookie: jar.h() }, redirect: "manual" }); jar.apply(r); }
  const cb = await r.text();
  const fa = cb.match(/<form[^>]*action=["']([^"']+)["']/i); if (!fa) throw new Error("MELI login: form di callback non trovato");
  const hid: Record<string, string> = {}; const re = /<input[^>]*>/gi; let m: RegExpExecArray | null;
  while ((m = re.exec(cb))) { const t = m[0]; if (!/type=["']hidden["']/i.test(t)) continue; const nm = t.match(/name=["']([^"']+)["']/i); const vm = t.match(/value=["']([^"']*)["']/i); if (nm) hid[nm[1]] = vm ? dec(vm[1]) : ""; }
  r = await fetch(dec(fa[1]), { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: jar.h() }, body: new URLSearchParams(hid), redirect: "manual" }); jar.apply(r);
  for (let i = 0; (r.status === 301 || r.status === 302) && i < 5; i++) { let n = r.headers.get("location"); if (!n) break; if (n.startsWith("/")) n = WWW + n; r = await fetch(n, { headers: { Cookie: jar.h() }, redirect: "manual" }); jar.apply(r); }
  await r.text().catch(() => "");
  const hr = await fetch(WWW, { headers: { Cookie: jar.h() } }); jar.apply(hr);
  if (!(await hr.text()).includes("Disconnetti")) throw new Error("MELI login: home non autenticata");
  return jar;
}
// Sessione riusata tra le chiamate: i cookie restano in msg_rese_stato.sessione per 20 minuti (si risparmia il login)
let _jar: Jar | null = null;
async function sessione(force = false) {
  if (_jar && !force) return _jar;
  const sb = admin();
  if (!force) {
    const { data: s } = await sb.from("msg_rese_stato").select("sessione").eq("id", 1).maybeSingle();
    if (s?.sessione?.at && Date.now() - s.sessione.at < 20 * 60_000) { const j = new Jar(); for (const [k, v] of Object.entries(s.sessione.c || {})) j.c.set(k, String(v)); _jar = j; return j; }
  }
  const { data, error } = await sb.from("meli_shared_credentials").select("username, password").eq("id", "rppsv01").maybeSingle();
  if (error || !data) throw new Error("Utenza Rete RPPSV01 non trovata");
  _jar = await login(data.username, data.password);
  await sb.from("msg_rese_stato").update({ sessione: { at: Date.now(), c: Object.fromEntries(_jar.c) } }).eq("id", 1);
  return _jar;
}
async function pagina(path: string) {
  for (let t = 0; t < 2; t++) {
    const jar = await sessione(t > 0);
    const r = await fetch(WWW + path, { headers: { Cookie: jar.h() }, redirect: "manual", signal: AbortSignal.timeout(85000) }); jar.apply(r);
    const html = r.status === 200 ? await r.text() : (await r.text().catch(() => ""), "");
    if (html.includes("Disconnetti")) return html;
  }
  throw new Error("Messaggerie: sessione non valida");
}

// ---------- lettura HTML (come rese-digital) ----------
const txt = (e: Element | null | undefined) => (e?.textContent || "").replace(/\s+/g, " ").trim();
const num = (s: string) => { const n = Number(String(s || "").replace(/[^\d,.-]/g, "").replace(/\./g, "").replace(",", ".")); return s && Number.isFinite(n) ? n : null; };
const dopo = (t: string, re: RegExp) => { const m = t.match(re); return m ? m[1].trim() : ""; };
const isoDa = (gma: string) => { const m = String(gma || "").match(/^(\d{2})\/(\d{2})\/(\d{4})$/); return m ? `${m[3]}-${m[2]}-${m[1]}` : null; };

function leggiElenco(html: string) {
  const doc = new DOMParser().parseFromString(html, "text/html")!;
  const rese = [...doc.querySelectorAll(".rese-list-box_item-wrapper")].map((n) => {
    const c = n as unknown as Element, t = txt(c);
    const link = (c.querySelector('a[href*="rese-in-lavorazione"]') as Element | null)?.getAttribute("href") || "";
    const q = new URLSearchParams(dec(link).split("?")[1] || "");
    return {
      numero: (txt(c.querySelector(".rese-list-box_item_top_subtitle")).match(/\d+/) || [""])[0] || q.get("rese") || "",
      cliente_codice: q.get("customerCode") || "",
      cliente_nome: txt(c.querySelector(".rese-list-box_item_top_title")),
      tipo: txt(c.querySelector(".rese-list-box_item_type > span, .rese-list-box_item_type span")),
      stato_des: txt(c.querySelector(".rese-list-box_item_status")),
      creazione: isoDa(dopo(t, /Creazione:\s*([\d/]+)/)),
      ultimo_cambio: isoDa(dopo(t, /Ultimo cambio stato:\s*([\d/]+)/)),
      colli: num(dopo(t, /Colli dichiarati:\s*([\d.]*)/)),
      copie_dichiarate: num(dopo(t, /Copie dichiarate:\s*([\d.]+)/)),
      copie_ricevute: num(dopo(t, /Copie ricevute:?\s*([\d.]+)/)),
      titoli: num(dopo(t, /Titoli dichiarati:\s*([\d.]+)/)),
      lordo: num(dopo(t, /Lordo dichiarato:\s*€?\s*([\d.,]+)/)),
    };
  }).filter((r) => r.numero);
  return { rese, altre: !!doc.querySelector(".pagination_scroll_next") && rese.length > 0 };
}

function leggiDettaglio(html: string) {
  const doc = new DOMParser().parseFromString(html, "text/html")!;
  const editori = [...doc.querySelectorAll(".autorizzazione-item")].map((n) => {
    const it = n as unknown as Element;
    const storico = it.querySelector(".show-storico") as Element | null;
    let copie = 0, valore = 0, autorizzate = 0, non_autorizzate = 0, righe = 0;
    for (const m of it.querySelectorAll(".autorizzazione-agente_small")) {
      const r = m as unknown as Element;
      const prezzo = txt(r.querySelector(".autorizzazione-agente_small_prezzo"));
      const c = num(r.getAttribute("data-return-request-quantity") || "") ?? num(dopo(prezzo, /Copie Dichiarate:\s*([\d.]+)/)) ?? 0;
      const tot = num(dopo(prezzo, /Totale cop\.:\s*€?\s*([\d.,]+)/)) ?? (num(dopo(prezzo, /Prezzo cop\.:\s*€?\s*([\d.,]+)/)) ?? 0) * c;
      const sel = (r.querySelector(".button-auth-agent.selected") as Element | null)?.getAttribute("data-authorization-level");
      copie += c; valore += tot; righe++;
      if (sel === "5") autorizzate += c; else if (sel === "4") non_autorizzate += c;
    }
    return { editore: txt(it.querySelector(".autorizzazione-item_codice")), editore_cod: storico?.getAttribute("data-vendor-code") || "", copie, valore, righe, autorizzate, non_autorizzate };
  });
  return { editori, altre: !!doc.querySelector(".pagination_scroll_next") && editori.length > 0 };
}

const gma = (d: Date) => { const s = d.toISOString().slice(0, 10); return `${s.slice(8, 10)}-${s.slice(5, 7)}-${s.slice(0, 4)}`; };
const BUDGET_MS = 50000;
const salvaStato = (sb: any, x: Record<string, unknown>) => sb.from("msg_rese_stato").upsert({ id: 1, ...x, errore: null });
// Ogni chiamata fa al massimo una pagina oltre il budget: con pagine lente (fino a 85 s) si resta sotto i 150 s della funzione

Deno.serve(async (req) => {
  const t0 = Date.now();
  try {
    const sb = admin();
    const { data: sec } = await sb.from("app_secrets").select("value").eq("name", "rese_cron").maybeSingle();
    if (!sec?.value || (req.headers.get("x-cron-key") || "") !== sec.value) return json({ error: "non autorizzato" }, 401);
    const body = await req.json().catch(() => ({}));
    const giorni = Number(body.giorni) > 0 ? Number(body.giorni) : 365;
    const dal = gma(new Date(Date.now() - giorni * 86400000)), al = gma(new Date());

    if (body.probe) {
      const p = body.probe;
      if (p.resa) {
        const q = new URLSearchParams({ rese: String(p.resa), customerCode: String(p.cliente) }); if (p.pagina) q.set("page", String(p.pagina));
        return json(leggiDettaglio(await pagina(`${LISTA}rese-in-lavorazione?${q}`)));
      }
      const q = new URLSearchParams({ view: "", from_date: p.dal ?? dal, to_date: p.al ?? al, status: String(p.stato || "3"), page: String(p.pagina || 1), typeView: "list_box" });
      const e = leggiElenco(await pagina(`${LISTA}?${q}`));
      return json({ n: e.rese.length, altre: e.altre, prima: e.rese[0], ultima: e.rese[e.rese.length - 1] });
    }

    // Rilevazione in corso (o nuova): fase "elenco" scorre stati e pagine, fase "dettaglio" apre le rese
    // da approvare e approvate per avere copie e valore per editore.
    let { data: st } = await sb.from("msg_rese_stato").select("*").eq("id", 1).maybeSingle();
    const nuova = !st || st.fase === "fatto";
    if (nuova && !body.avvia) return json({ ok: true, niente_da_fare: true });
    if (nuova) {
      st = { id: 1, fase: "elenco", stato_idx: 0, pagina: 1, coda: [], coda_idx: 0, rese: [], editori: [], iniziato: new Date().toISOString(), errore: null, tentativi: 0, saltate: [] };
      await sb.from("msg_rese_stato").upsert(st);
    }
    const rese: any[] = st.rese || [], editori: any[] = st.editori || [];
    let { fase, stato_idx, pagina: pag, coda_idx } = st;
    const coda: any[] = st.coda || [], saltate: any[] = st.saltate || [];
    let tentativi: number = st.tentativi || 0;

    while (fase !== "fatto" && Date.now() - t0 < BUDGET_MS) {
      if (fase === "elenco") {
        const stato = STATI_LAVORAZIONE[stato_idx];
        const q = new URLSearchParams({ view: "", from_date: dal, to_date: al, status: stato, page: String(pag), typeView: "list_box" });
        // Le pagine profonde a volte non rispondono: dopo 3 tentativi la pagina si salta (e resta segnata in saltate)
        let e;
        try { e = leggiElenco(await pagina(`${LISTA}?${q}`)); tentativi = 0; }
        catch (err) {
          tentativi++;
          if (tentativi < 3) { await salvaStato(sb, { fase, stato_idx, pagina: pag, coda, coda_idx, rese, editori, tentativi, saltate }); throw err; }
          saltate.push({ stato, pagina: pag }); tentativi = 0;
          const prec = saltate[saltate.length - 2];
          e = { rese: [], altre: !(prec && prec.stato === stato && prec.pagina === pag - 1) };   // due pagine di fila saltate: stato finito
        }
        const visti = new Set(rese.map((r) => r.numero));
        for (const r of e.rese) if (!visti.has(r.numero)) rese.push({ ...r, stato });
        if (e.altre && pag < 300) pag++;
        else { stato_idx++; pag = 1; if (stato_idx >= STATI_LAVORAZIONE.length) { fase = "dettaglio"; coda.push(...rese.filter((r) => r.stato === "3" || r.stato === "4").map((r) => ({ numero: r.numero, cliente: r.cliente_codice, pagina: 0 }))); coda_idx = 0; } }
      } else if (fase === "dettaglio") {
        if (coda_idx >= coda.length) { fase = "salva"; continue; }
        // 5 rese alla volta in parallelo (il sito risponde lento ma regge le richieste insieme);
        // una resa con più pagine di editori rimette in coda la pagina successiva
        await sessione();
        const blocco = coda.slice(coda_idx, coda_idx + 5);
        coda_idx += blocco.length;
        await Promise.all(blocco.map(async (c) => {
          const q = new URLSearchParams({ rese: c.numero, customerCode: c.cliente }); if (c.pagina) q.set("page", String(c.pagina));
          try {
            const d = leggiDettaglio(await pagina(`${LISTA}rese-in-lavorazione?${q}`));
            for (const ed of d.editori) editori.push({ numero: c.numero, ...ed });
            if (d.altre && c.pagina < 50) coda.push({ ...c, pagina: c.pagina ? c.pagina + 1 : 1 });
          } catch (_e) { saltate.push({ resa: c.numero, pagina: c.pagina }); }
        }));
      }
      if (fase === "elenco" || fase === "dettaglio") await salvaStato(sb, { fase, stato_idx, pagina: pag, coda, coda_idx, rese, editori, tentativi, saltate });
      if (fase === "salva") {
        const rilevato = new Date().toISOString();
        const righe = rese.map((r) => ({ rilevato, ...r }));
        await sb.from("msg_rese").delete().neq("numero", "");
        for (let i = 0; i < righe.length; i += 500) { const { error } = await sb.from("msg_rese").insert(righe.slice(i, i + 500)); if (error) throw new Error("msg_rese: " + error.message); }
        // stesso editore su più pagine della stessa resa: si somma
        const m = new Map<string, any>();
        for (const e of editori) { const k = e.numero + "|" + (e.editore_cod || e.editore); const x = m.get(k); if (x) { x.copie += e.copie; x.valore += e.valore; x.righe += e.righe; x.autorizzate += e.autorizzate; x.non_autorizzate += e.non_autorizzate; } else m.set(k, { ...e }); }
        const re = [...m.values()].map((e) => ({ rilevato, numero: e.numero, editore_cod: e.editore_cod || "?", editore: e.editore, copie: e.copie, valore: Math.round(e.valore * 100) / 100, righe: e.righe, copie_autorizzate: e.autorizzate, copie_non_autorizzate: e.non_autorizzate }));
        await sb.from("msg_rese_editori").delete().neq("numero", "");
        for (let i = 0; i < re.length; i += 500) { const { error } = await sb.from("msg_rese_editori").insert(re.slice(i, i + 500)); if (error) throw new Error("msg_rese_editori: " + error.message); }
        await sb.from("msg_rese_stato").upsert({ id: 1, fase: "fatto", stato_idx: 0, pagina: 1, coda: [], coda_idx: 0, rese: [], editori: [], errore: null, finito: rilevato, n_rese: righe.length, tentativi: 0, saltate });
        return json({ ok: true, fatto: true, rese: righe.length, editori: re.length });
      }
    }
    await sb.from("msg_rese_stato").upsert({ id: 1, fase, stato_idx, pagina: pag, coda, coda_idx, rese, editori, tentativi, saltate, errore: null });
    return json({ ok: true, fase, stato: STATI_LAVORAZIONE[stato_idx], pagina: pag, rese: rese.length, coda: `${coda_idx}/${coda.length}` });
  } catch (e) {
    const msg = (e as Error).message;
    try { await admin().from("msg_rese_stato").update({ errore: msg.slice(0, 1000) }).eq("id", 1); } catch (_e) { /* */ }
    return json({ error: msg }, 502);
  }
});
