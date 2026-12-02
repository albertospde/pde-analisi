"""Mensili Messaggerie (PPSVMAFR) dall'SFTP al database, senza passare dal PC.

A inizio mese Messaggerie toglie i giornalieri PPSVMAGG dall'SFTP e pubblica un mensile unico, più corretto
(nomi tipo PPSVMAFR.MA0 = ottobre, PPSVMAFR.MB0 = novembre; il mese vero si legge dalla testata MA00).
Questo script, nel workflow "Tableau e mensili":
  1. chiede alla edge function msg-import-automatico l'accesso all'SFTP (azione "sftp-accesso") e i mensili
     già importati (azione "mensili");
  2. per ogni PPSVMAFR di un mese già finito e non ancora importato, lo scarica e lo carica come
     importa_storico.py --solo-movimenti (numero AAAAMM, stato 'da chiudere');
  3. la chiusura la fa di notte pg_cron msg-import-chiudi, che toglie i giornalieri dello stesso mese
     (docs/sql/2026-12-02-mensile-sostituisce-giornalieri.sql); il mattino dopo il workflow del mattino
     archivia il mese in Parquet.
Variabile MSG_IMPORT_CRON_KEY (secret di GitHub). Nei messaggi solo nomi di file e totali.
"""
import base64
import datetime
import hashlib
import os
import re
import sys
import tempfile

import paramiko

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import importa_storico  # noqa: E402

NOME = re.compile(r"^PPSVMAFR[._]", re.I)
GIA_DENTRO = {"completata", "da chiudere"}


def mese_testata(sftp, percorso):
    """AAAAMM dalla testata MA00 (posizioni 13-20 = AAAAMMGG) o dalla prima riga MAMA."""
    with sftp.open(percorso, "rb") as f:
        riga = f.read(813).decode("cp1252", errors="replace")
    if riga.startswith("MA00"):
        d = riga[12:20].strip()
        if d.isdigit():
            return int(d[:6])
    if riga.startswith("MAMA"):
        return int(riga[18:24])
    return None


def collega(acc):
    sock = paramiko.Transport((acc["host"], int(acc.get("porta") or 22)))
    sock.start_client(timeout=60)
    chiave = sock.get_remote_server_key()
    impronta = "SHA256:" + base64.b64encode(hashlib.sha256(chiave.asbytes()).digest()).decode().rstrip("=")
    attesa = (acc.get("impronta_server") or "").rstrip("=")
    if attesa and impronta != attesa:
        sock.close()
        raise RuntimeError("L'impronta del server SFTP non è quella attesa: non mi collego")
    sock.auth_password(acc["utente"], acc["password"])
    return sock, paramiko.SFTPClient.from_transport(sock)


def main():
    if not os.environ.get("MSG_IMPORT_CRON_KEY"):
        sys.exit("Manca la variabile MSG_IMPORT_CRON_KEY")
    importa_storico.SOLO_MOVIMENTI = True
    fatti = {m["file"]: m["stato"] for m in importa_storico.job("mensili")["mensili"]}
    mese_corrente = int(datetime.date.today().strftime("%Y%m"))
    acc = importa_storico.job("sftp-accesso")
    errori = 0
    with tempfile.TemporaryDirectory() as tmp:
        # Prima si scaricano tutti i mensili da fare e si chiude l'SFTP: il server chiude le connessioni
        # ferme, e l'import di un mese dura minuti (il 2/12/2026 il secondo file non si è più scaricato).
        sock, sftp = collega(acc)
        scaricati = []
        try:
            cartella = acc.get("cartella_remota") or "/"
            nomi = sorted(a.filename for a in sftp.listdir_attr(cartella) if NOME.match(a.filename))
            da_fare = []
            for nome in nomi:
                mese = mese_testata(sftp, f"{cartella.rstrip('/')}/{nome}")
                stato = fatti.get(mese)
                print(f"{nome}: mese {mese}, {'già importato (' + stato + ')' if stato in GIA_DENTRO else 'da importare' if mese and mese < mese_corrente else 'non ancora chiuso, lo salto'}", flush=True)
                if mese and mese < mese_corrente and stato not in GIA_DENTRO:
                    da_fare.append((mese, nome))
            for mese, nome in sorted(da_fare, reverse=True):   # dal più recente, come importa_storico
                locale = os.path.join(tmp, nome)
                sftp.get(f"{cartella.rstrip('/')}/{nome}", locale)
                print(f"Scaricato {nome} ({os.path.getsize(locale) // 1048576} MB)", flush=True)
                scaricati.append((nome, locale))
        finally:
            sftp.close()
            sock.close()
        for nome, locale in scaricati:
            try:
                if not importa_storico.importa(locale):
                    errori += 1
            except Exception as e:
                errori += 1
                print(f"ERRORE {nome}: {str(e)[:300]}", flush=True)
                importa_storico.job("registra", ok=False, messaggio=f"Mensile {nome} non importato: {str(e)[:500]}")
            os.remove(locale)
        if not scaricati:
            print("Nessun mensile nuovo", flush=True)
    sys.exit(1 if errori else 0)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    main()
