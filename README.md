# Olist · Ventes, livraisons et satisfaction client

**[Rapport de 8 pages](docs/rapport.pdf) · [Présentation](docs/soutenance.pdf) · [Tableau de bord Power BI](dashboard/Olist.pbix) · [Notebook exécuté](notebook/prediction_mecontents.ipynb)**

Où concentrer les efforts de livraison pour aider le plus de clients ? Sur la place de marché brésilienne Olist, Alagoas affiche le taux de retard le plus élevé (21,4 %), tandis que Rio de Janeiro concentre à lui seul **22,9 % des retards du pays**. Cette distinction entre taux et volume guide nos recommandations.

| Commandes avec articles | CA brut hors port | Livraisons à temps | Note moyenne à temps → en retard |
|---:|---:|---:|---:|
| 98 666 | 13,59 M R$ | 93,2 % | 4,29 → 2,27 sur 5 |

*Ensemble de la période 2016–2018. La vue Direction ci-dessous est filtrée sur 2018.*

![Vue Direction avec les indicateurs commerciaux, le chiffre d’affaires mensuel et la carte du Brésil](dashboard/captures/1_direction.png)

## Trois décisions pour la direction

- **Transport à Rio.** De novembre 2017 à mars 2018, Rio a enregistré 1 150 retards. En éviter la moitié aurait représenté 575 livraisons à temps supplémentaires. La répétition annuelle de ce pic reste à confirmer.
- **Contact client.** La part des notes de 1 ou 2 sur 5 passe de 32,1 % pour un à trois jours de retard à 67,7 % pour quatre à sept jours. Nous proposons de prévenir le client dès le dépassement de la date promise.
- **Suivi des vendeurs.** Sept vendeurs ayant au moins 20 commandes obtiennent une note moyenne inférieure à 3. Un suivi sur 60 jours permettrait de mesurer leurs progrès.

<details>
<summary><strong>Voir la page Opérations</strong> · retards, notes et vendeurs</summary>

![Filtres par État et catégorie, notes selon le retard et vendeurs à surveiller](dashboard/captures/2_operations.png)

</details>

## Des fichiers CSV aux scores de risque

Les huit fichiers sources passent par trois schémas PostgreSQL. `src` conserve les valeurs brutes, `staging` contrôle les types et isole les rejets, puis `dw` alimente Power BI et le modèle prédictif.

La table des ventes contient **une ligne par article**. Pour éviter de compter plusieurs fois la note d’une commande, les indicateurs de satisfaction utilisent la vue `dw.v_commande`. Les paiements sont stockés séparément. Le contrôle de chargement retrouve les 112 650 articles et les 13 591 643,70 R$ de la source, tous statuts confondus.

[Schéma en étoile](docs/schema_etoile.drawio) · [Choix de modélisation](docs/justification_schema.pdf) · [Analyses SQL](sql/analyse.sql) · [Données d’apprentissage](sql/apprentissage.sql)

### Quelles commandes traiter en priorité ?

Le notebook compare un arbre de décision et une forêt aléatoire pour anticiper les notes inférieures ou égales à 2. Sur les 383 commandes les plus à risque du test, **63 %** ont reçu une mauvaise note, contre **9,7 %** sur l’ensemble du test.

Au seuil de 0,60, la forêt détecte 31,9 % des commandes mal notées. Elle aide donc à prioriser les appels, mais manque environ deux cas sur trois. Le rapport détaille les limites du découpage temporel et le risque qu’un appel à la livraison arrive après la réponse à l’enquête.

<details>
<summary><strong>Voir la page Clients à risque</strong> · scores et commandes à contacter</summary>

![Liste des commandes classées par risque dans Power BI](dashboard/captures/3_clients_a_risque.png)

</details>

## Reproduire le projet

### 1. Préparer les données

Installer PostgreSQL avec `psql`, Python et, pour consulter le fichier PBIX, Power BI Desktop. Télécharger le [jeu de données public Olist sur Kaggle](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce) et extraire les CSV directement dans `data/raw/` à la racine du dépôt.

### 2. Construire l’entrepôt

> [!WARNING]
> Utiliser une base dédiée et vide. Le script de création supprime puis recrée les schémas `src`, `staging` et `dw`, ainsi que leurs objets.

Exécuter depuis la racine dans PowerShell. Adapter le port et l’utilisateur à l’installation locale, puis conserver cette session pour Jupyter.

```powershell
$env:PGHOST = "localhost"
$env:PGPORT = "5432"
$env:PGUSER = "postgres"
$env:PGDATABASE = "olist"

createdb olist
psql -d olist -v ON_ERROR_STOP=1 -f sql/creation.sql
psql -d olist -v ON_ERROR_STOP=1 -f sql/etl.sql
psql -d olist -v ON_ERROR_STOP=1 -f sql/analyse.sql
```

### 3. Entraîner les modèles et actualiser Power BI

Configurer l’authentification PostgreSQL locale pour Python, puis lancer le notebook.

```powershell
New-Item -ItemType Directory -Force docs/figures
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install jupyterlab pandas matplotlib scikit-learn joblib "psycopg[binary]"
.\.venv\Scripts\python.exe -m jupyter lab notebook/prediction_mecontents.ipynb
```

Exécuter les cellules dans l’ordre. La dernière appelle [le script d’écriture des scores](notebook/ecrire_scores.py) pour alimenter `dw.score_mecontentement`. Ouvrir ensuite [Olist.pbix](dashboard/Olist.pbix), adapter la source PostgreSQL au serveur local et actualiser les données.

## Équipe Phoenix

**ENSA Tétouan · Informatique décisionnelle · 2026–2027**

| Auteurs | GitHub |
|---|---|
| Soulama Doubie Judicael Noé | [@BrainCoder3](https://github.com/BrainCoder3) |
| Simbre Achraf | [@Achraf-cyber](https://github.com/Achraf-cyber) |

Encadrement assuré par Nisrin El Ayat.
