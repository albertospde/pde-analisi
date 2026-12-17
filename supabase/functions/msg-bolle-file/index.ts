// msg-bolle-file (PDE Analisi): legge un PPSVMAGG dal bucket sftp-messaggerie e salva le righe di fornito con il numero
// di bolla (pos. 524-533) in msg_bolle_file, per agganciarle ai DDT del portale ordini. { percorso, file }.
// Solo con header x-cron-key = app_secrets.impegnato_cron.
import { createClient } from "jsr:@supabase/supabase-js@2";
const json = (d: unknown, s = 200) => new Response(JSON.stringify(d), { status: s, headers: { "Content-Type": "application/json" } });
Deno.serve(async (req) => {
  try {
    const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const { data: sec } = await sb.from("app_secrets").select("value").eq("name", "impegnato_cron").maybeSingle();
    if (!sec?.value || req.headers.get("x-cron-key") !== sec.value) return json({ error: "non autorizzato" }, 401);
    const { percorso, file } = await req.json();
    if (!/^\d{4}-\d{2}-\d{2}\/PPSVMAGG\.\d{3}$/.test(String(percorso)) || !Number.isInteger(file)) return json({ error: "parametri" }, 400);
    const { data: url, error: eu } = await sb.storage.from("sftp-messaggerie").createSignedUrl(percorso, 300);
    if (eu) throw eu;
    const res = await fetch(url.signedUrl);
    if (!res.ok || !res.body) throw new Error("download " + res.status);
    const campo = (r: string, a: number, b: number) => r.slice(a - 1, b).trim();
    let resto = "", n = 0, tot = 0, blocco: unknown[] = [];
    const salva = async () => {
      if (!blocco.length) return;
      const { error } = await sb.from("msg_bolle_file").upsert(blocco);
      if (error) throw error;
      tot += blocco.length; blocco = [];
    };
    const riga = async (r: string) => {
      if (!r.startsWith("MAMA")) return;
      n++;
      if (r.charAt(265) !== "F") return;
      const d = campo(r, 19, 26);
      blocco.push({ file, riga: n, data: `${d.slice(0, 4)}-${d.slice(4, 6)}-${d.slice(6, 8)}`, bolla: campo(r, 524, 533), ean: campo(r, 276, 288),
        cliente: campo(r, 39, 46).replace(/^0+/, ""), destinatario: campo(r, 99, 106), data_ordine: campo(r, 107, 112), causale: campo(r, 375, 378), canale: campo(r, 371, 374),
        copie: Number(campo(r, 47, 51)) || 0, prezzo: (Number(campo(r, 56, 62)) || 0) / 100 });
      if (blocco.length >= 2000) await salva();
    };
    const dec = new TextDecoder("latin1"), reader = res.body.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      const t = (resto + dec.decode(value, { stream: true })).split(/\r?\n/);
      resto = t.pop() || "";
      for (const r of t) await riga(r);
    }
    if (resto) await riga(resto);
    await salva();
    return json({ ok: true, file, righe: n, fornito: tot });
  } catch (e) { return json({ error: String((e as Error).message || e) }, 500); }
});
