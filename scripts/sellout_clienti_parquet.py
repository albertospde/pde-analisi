"""Sellout per cliente in Parquet (docs/sql/2026-12-09-sellout-clienti.sql).

scripts/tableau.mjs scarica dal foglio Tableau "PDE ANALISI sellout clienti" un JSON per giorno nella cartella
sellout_clienti_out ([ean, codice cliente, copie]). Qui, per ogni mese toccato:
  1. si scarica il Parquet del mese già nel bucket msg-parquet (sellout_clienti/AAAA-MM.parquet), se c'è;
  2. si tolgono i giorni riscaricati e si aggiungono quelli nuovi (ordinati per EAN, giorno, cliente: comprime meglio);
  3. si ricarica il file e si registra il mese con i suoi giorni (msg_sellout_clienti_mesi).
Nel database solo il registro: i dati sono troppi (il solo sellout per titolo e giorno pesa 410 MB).

Poi calcola la parte esclusa del sellout (docs/sql/2026-12-14-sellout-esclusioni.sql): per le regole di
msg_sellout_esclusioni (editore + gruppo di clienti, es. Amazon) somma per giorno ed EAN le copie dei clienti esclusi
e le salva in msg_sellout_escluso. Lo fa per i giorni appena riscaricati e per quelli non ancora calcolati con la
versione attuale delle regole (la prima volta e dopo ogni cambio di regole: tutto lo storico).

Lo esegue GitHub Actions dopo tableau.mjs (.github/workflows/tableau-mensili.yml). Variabile: MSG_IMPORT_CRON_KEY.
Richiede pyarrow. Nei messaggi solo date e conteggi (il log di GitHub è pubblico).
"""
import datetime as dt
import io
import json
import os
import sys
import urllib.request

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.parquet as pq

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from importa_storico import job  # noqa: E402

CARTELLA = "sellout_clienti_out"
SCHEMA = pa.schema([("data", pa.date32()), ("ean", pa.string()), ("codice_cliente", pa.string()), ("copie", pa.int32())])


def main():
    tabelle = salva_parquet()
    try:
        calcola_esclusi(tabelle)
    except Exception as e:  # il Parquet è già salvato: le esclusioni si riprovano la sera dopo
        print(f"Esclusioni del sellout non calcolate: {str(e)[:300]}")
        sys.exit(1)


def leggi_mese(mese):
    url = job("parquet-leggi-url", percorso=f"sellout_clienti/{mese}.parquet").get("url")
    if not url:
        return None
    with urllib.request.urlopen(url, timeout=300) as res:
        return pq.read_table(io.BytesIO(res.read())).cast(SCHEMA)


def calcola_esclusi(tabelle):
    """Copie da togliere per giorno ed EAN, per i giorni riscaricati e quelli non ancora calcolati."""
    piano = job("sellout-escluso-piano")
    versione, regole, eans = piano["versione"], piano["regole"], piano["eans"]
    fatti = set(piano["giorni"])
    registrati = sorted({g["data"] for g in job("sellout-clienti-giorni")["giorni"]})
    nuovi = set(tabelle["_giorni"])
    da_fare = [g for g in registrati if g in nuovi or g not in fatti]
    if not da_fare:
        print("Esclusioni del sellout: niente da ricalcolare")
        return
    per_editore = {}   # codice editore -> [(clienti, dal, al)]
    for r in regole:
        per_editore.setdefault(r["codice_editore"], []).append(
            (set(r["clienti"] or []), r["dal"] or "0000-00-00", r["al"] or "9999-99-99"))
    valori_ean = pa.array(list(eans.keys()), pa.string())
    totale = 0
    for mese in sorted({g[:7] for g in da_fare}):
        giorni = [g for g in da_fare if g.startswith(mese)]
        tab = tabelle.get(mese)
        if tab is None:
            tab = leggi_mese(mese)
        somme = {}
        if tab is not None and tab.num_rows and per_editore:
            sel = tab.filter(pc.is_in(tab["ean"], value_set=valori_ean))
            sel = sel.filter(pc.is_in(sel["data"], value_set=pa.array([dt.date.fromisoformat(g) for g in giorni], pa.date32())))
            for d, ean, cli, copie in zip(*(sel[c].to_pylist() for c in ("data", "ean", "codice_cliente", "copie"))):
                g = d.isoformat()
                if any(cli in c and dal <= g <= al for c, dal, al in per_editore.get(eans.get(ean), [])):
                    somme[(g, ean)] = somme.get((g, ean), 0) + int(copie)
        righe = [{"data": g, "ean": e, "codice_editore": eans[e], "copie": c} for (g, e), c in somme.items() if c]
        for i in range(0, len(giorni), 10):   # a blocchi di 10 giorni: ogni chiamata sostituisce i suoi giorni
            blocco = giorni[i:i + 10]
            job("sellout-escluso-carica", versione=versione, giorni=blocco, righe=[r for r in righe if r["data"] in blocco])
        totale += len(righe)
        print(f"Esclusioni {mese}: {len(giorni)} giorni, {len(righe)} righe, {sum(r['copie'] for r in righe)} copie escluse")
    print(f"Esclusioni del sellout: {len(da_fare)} giorni ricalcolati, {totale} righe")


def salva_parquet():
    """Salva i giorni scaricati nei Parquet mensili. Restituisce le tabelle dei mesi toccati e i giorni nuovi."""
    tabelle = {"_giorni": []}
    if not os.path.isdir(CARTELLA):
        print("Nessun giorno di sellout per cliente da salvare")
        return tabelle
    nuovi = {}   # giorno -> righe
    for nome in sorted(os.listdir(CARTELLA)):
        if nome.endswith(".json"):
            with open(os.path.join(CARTELLA, nome), encoding="utf-8") as f:
                nuovi[nome[:-5]] = json.load(f)
    if not nuovi:
        print("Nessun giorno di sellout per cliente da salvare")
        return tabelle
    tabelle["_giorni"] = sorted(nuovi)
    registrati = {g["data"] for g in job("sellout-clienti-giorni")["giorni"]}
    mesi = sorted({g[:7] for g in nuovi})
    for mese in mesi:
        percorso = f"sellout_clienti/{mese}.parquet"
        giorni_nuovi = sorted(g for g in nuovi if g.startswith(mese))
        vecchia = None
        url = job("parquet-leggi-url", percorso=percorso).get("url")
        if url:
            try:
                with urllib.request.urlopen(url, timeout=300) as res:
                    vecchia = pq.read_table(io.BytesIO(res.read())).cast(SCHEMA)
            except Exception as e:  # file non ancora caricato: si parte da zero
                print(f"{mese}: Parquet precedente non letto ({str(e)[:100]})")
        parti = []
        if vecchia is not None and vecchia.num_rows:
            togli = pa.array([dt.date.fromisoformat(g) for g in giorni_nuovi], pa.date32())
            parti.append(vecchia.filter(pc.invert(pc.is_in(vecchia["data"], value_set=togli))))
        righe = [(dt.date.fromisoformat(g), r[0], r[1], int(r[2])) for g in giorni_nuovi for r in nuovi[g]]
        if righe:
            col = list(zip(*righe))
            parti.append(pa.table([pa.array(col[0], pa.date32()), pa.array(col[1], pa.string()),
                                   pa.array(col[2], pa.string()), pa.array(col[3], pa.int32())], schema=SCHEMA))
        tab = pa.concat_tables(parti) if parti else SCHEMA.empty_table()
        tab = tab.sort_by([("ean", "ascending"), ("data", "ascending"), ("codice_cliente", "ascending")])
        buf = io.BytesIO()
        pq.write_table(tab, buf, compression="zstd", compression_level=9, row_group_size=200_000)
        url = job("parquet-url", percorso=percorso)["url"]
        req = urllib.request.Request(url, data=buf.getvalue(), method="PUT",
                                     headers={"Content-Type": "application/octet-stream", "x-upsert": "true"})
        with urllib.request.urlopen(req, timeout=300) as res:
            res.read()
        giorni = sorted({g for g in registrati if g.startswith(mese)} | set(giorni_nuovi))
        copie = int(pc.sum(tab["copie"]).as_py() or 0) if tab.num_rows else 0
        job("sellout-clienti-registra", mese=mese + "-01", percorso=percorso, giorni=giorni, righe=tab.num_rows, copie=copie)
        print(f"{mese}: {len(giorni_nuovi)} giorni nuovi, {len(giorni)} in tutto, {tab.num_rows} righe, "
              f"{copie} copie, {len(buf.getvalue()) // 1024} KB")
        tabelle[mese] = tab
    return tabelle


if __name__ == "__main__":
    main()
