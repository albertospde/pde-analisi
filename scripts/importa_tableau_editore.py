"""Storico di un editore dal CSV del foglio Tableau PDEANALISI (docs/sql/2026-12-16-storico-contrasto.sql).

Serve per gli editori che i mensili Messaggerie dello storico non hanno (Contrasto, 698). Il CSV ha giorno, cliente,
EAN, copie e lordo; il netto lo stima il database alla chiusura. Si carica come file 900000 + codice editore e lo
chiude pg_cron la sera (msg-import-chiudi, dalle 22:00); il mattino dopo il workflow lo archivia in Parquet.

Uso:  py scripts/importa_tableau_editore.py --prova 698 2026-09-30 file.csv    legge e mostra i totali, non carica
      py scripts/importa_tableau_editore.py 698 2026-09-30 file.csv            carica fino a quel giorno compreso
Variabile d'ambiente per caricare: MSG_IMPORT_CRON_KEY. Prima va lanciato l'SQL.
"""
import csv
import os
import sys
from collections import defaultdict
from decimal import Decimal

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from importa_storico import BLOCCO, job  # noqa: E402

MESI = {m: n for n, m in enumerate(("gennaio febbraio marzo aprile maggio giugno luglio agosto settembre ottobre "
                                    "novembre dicembre").split(), 1)}


def leggi(percorso, codice, fino):
    righe = defaultdict(lambda: [Decimal(0), Decimal(0)])
    with open(percorso, encoding="utf-8-sig", newline="") as f:
        for r in csv.DictReader(f):
            if not r["Valori misure"]:
                continue
            if r["Editore (cod.)"].lstrip("0") != codice.lstrip("0"):
                raise ValueError(f"riga di un altro editore: {r['Editore (cod.)']}")
            data = f"{r['Anno di Data di riferimento']}-{MESI[r['Mese di Data di riferimento']]:02d}-{int(r['Giorno di Data di riferimento']):02d}"
            if data > fino:
                continue
            cliente = r["Dest. Merci (cod.)"]
            if len(cliente) != 10 or not cliente.startswith("00"):
                raise ValueError(f"codice cliente inatteso: {cliente!r}")
            valore = Decimal(r["Valori misure"].replace(".", "").replace(",", "."))
            mov = r["Fornito / Reso"][0]
            misura = {"COPIE": 0, "VALORE": 1}[r["Nomi misure"]]
            # In Tableau il reso è negativo, nel database positivo
            righe[(data, r["EAN13 anagrafica"], cliente[2:], mov)][misura] += -valore if mov == "R" else valore
    return [{"data": k[0], "ean": k[1], "codice_cliente": k[2], "movimento": k[3], "lancio": False,
             "copie": int(v[0]), "lordo": float(v[1]), "netto": 0} for k, v in sorted(righe.items()) if v[0] or v[1]]


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    prova = "--prova" in sys.argv
    codice, fino, percorso = [a for a in sys.argv[1:] if a != "--prova"]
    mov = leggi(percorso, codice, fino)
    numero = 900000 + int(codice)
    tot = {m: (sum(r["copie"] for r in mov if r["movimento"] == m), round(sum(r["lordo"] for r in mov if r["movimento"] == m), 2)) for m in "FR"}
    print(f"Editore {codice}, file {numero}: {len(mov)} righe, dal {mov[0]['data']} al {mov[-1]['data']}, "
          f"{len({r['ean'] for r in mov})} titoli, {len({r['codice_cliente'] for r in mov})} clienti")
    print(f"Fornito {tot['F'][0]} copie, {tot['F'][1]} € · reso {tot['R'][0]} copie, {tot['R'][1]} € (lordo)")
    negative = sum(1 for r in mov if r["copie"] < 0 or r["lordo"] < 0)
    if negative:
        print(f"Righe con segno opposto (rettifiche): {negative}")
    if prova:
        print("Prova: non ho caricato niente.")
        return 0
    if not os.environ.get("MSG_IMPORT_CRON_KEY"):
        sys.exit("Manca la variabile MSG_IMPORT_CRON_KEY")
    nome = f"TABLEAU_{codice}"
    job("inizia", file=numero, nome_file=nome, data_file=mov[-1]["data"], righe_file=len(mov))
    for k in range(0, len(mov), BLOCCO):
        job("movimenti", file=numero, righe=mov[k:k + BLOCCO])
    db = job("da-chiudere", file=numero)
    ok = (db["righe_caricate"], db["copie_fornite"], db["copie_rese"]) == (len(mov), tot["F"][0], tot["R"][0])
    job("registra", ok=ok, messaggio=f"Caricato {nome}: {db['righe_caricate']} righe, "
        + ("uguali al file, si chiude stasera" if ok else "ATTENZIONE: totali diversi dal file"))
    print("OK, si chiude stasera dalle 22:00" if ok else "KO: totali diversi dal file")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
