"""Sellout per cliente in Parquet (docs/sql/2026-12-09-sellout-clienti.sql).

scripts/tableau.mjs scarica dal foglio Tableau "PDE ANALISI sellout clienti" un JSON per giorno nella cartella
sellout_clienti_out ([ean, codice cliente, copie]). Qui, per ogni mese toccato:
  1. si scarica il Parquet del mese già nel bucket msg-parquet (sellout_clienti/AAAA-MM.parquet), se c'è;
  2. si tolgono i giorni riscaricati e si aggiungono quelli nuovi (ordinati per EAN, giorno, cliente: comprime meglio);
  3. si ricarica il file e si registra il mese con i suoi giorni (msg_sellout_clienti_mesi).
Nel database solo il registro: i dati sono troppi (il solo sellout per titolo e giorno pesa 410 MB).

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
    if not os.path.isdir(CARTELLA):
        print("Nessun giorno di sellout per cliente da salvare")
        return
    nuovi = {}   # giorno -> righe
    for nome in sorted(os.listdir(CARTELLA)):
        if nome.endswith(".json"):
            with open(os.path.join(CARTELLA, nome), encoding="utf-8") as f:
                nuovi[nome[:-5]] = json.load(f)
    if not nuovi:
        print("Nessun giorno di sellout per cliente da salvare")
        return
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


if __name__ == "__main__":
    main()
