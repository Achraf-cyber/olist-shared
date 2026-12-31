import os
from datetime import datetime
from pathlib import Path

import joblib
import pandas as pd
import psycopg

RACINE = Path(__file__).resolve().parent.parent


def connexion():
    return psycopg.connect(
        host=os.getenv("PGHOST", "localhost"), port=os.getenv("PGPORT", "5440"),
        user=os.getenv("PGUSER", "postgres"), dbname=os.getenv("PGDATABASE", "olist"))


def main():
    m = joblib.load(RACINE / "notebook" / "modele.joblib")
    requete = (RACINE / "sql" / "apprentissage.sql").read_text(encoding="utf-8")
    with connexion() as cx:
        cur = cx.execute(requete)
        df = pd.DataFrame(cur.fetchall(), columns=[c.name for c in cur.description])
        df = df[pd.to_datetime(df["date_achat"]) >= m["date_coupure"]].copy()
        df["proba"] = m["modele"].predict_proba(df[m["variables"]])[:, 1]
        df["classe"] = (df["proba"] >= m["seuil"]).astype(int)

        maintenant = datetime.now()
        cx.execute("TRUNCATE dw.score_mecontentement")
        with cx.cursor() as cur, cur.copy(
            "COPY dw.score_mecontentement (order_id, probabilite, classe_predite, date_calcul) FROM STDIN"
        ) as copie:
            for ligne in df[["order_id", "proba", "classe"]].itertuples(index=False):
                copie.write_row((ligne.order_id, round(float(ligne.proba), 5), int(ligne.classe), maintenant))
        n, risque = cx.execute(
            "SELECT count(*), sum(classe_predite) FROM dw.score_mecontentement").fetchone()
        if n != len(df):
            raise RuntimeError(f"{n} scores en base pour {len(df)} commandes")
    print(f"{n} commandes notées, dont {risque} à risque (seuil {m['seuil']:.3f})")


if __name__ == "__main__":
    main()
