\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

BEGIN;

TRUNCATE src.orders, src.order_items, src.order_payments, src.order_reviews,
         src.customers, src.sellers, src.products, src.category_translation;
TRUNCATE staging.commande, staging.avis, staging.rejets, staging.qualite RESTART IDENTITY;
TRUNCATE dw.fait_ventes, dw.fait_paiements, dw.score_mecontentement, dw.dim_date, dw.dim_client,
         dw.dim_vendeur, dw.dim_produit, dw.dim_geographie, dw.dim_statut,
         dw.dim_mode_paiement RESTART IDENTITY;

\echo '--- 1. Chargement des fichiers bruts'
\copy src.orders FROM 'data/raw/olist_orders_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.order_items FROM 'data/raw/olist_order_items_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.order_payments FROM 'data/raw/olist_order_payments_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.order_reviews FROM 'data/raw/olist_order_reviews_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.customers FROM 'data/raw/olist_customers_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.sellers FROM 'data/raw/olist_sellers_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.products FROM 'data/raw/olist_products_dataset.csv' WITH (FORMAT csv, HEADER true)
\copy src.category_translation FROM 'data/raw/product_category_name_translation.csv' WITH (FORMAT csv, HEADER true)

CREATE INDEX IF NOT EXISTS ix_src_items_order ON src.order_items (order_id);
CREATE INDEX IF NOT EXISTS ix_src_pay_order   ON src.order_payments (order_id);
CREATE INDEX IF NOT EXISTS ix_src_rev_order   ON src.order_reviews (order_id);
ANALYZE src.orders; ANALYZE src.order_items; ANALYZE src.order_payments;
ANALYZE src.order_reviews; ANALYZE src.customers; ANALYZE src.products; ANALYZE src.sellers;

INSERT INTO staging.qualite
SELECT 1, 'Commandes sans date de livraison', count(*),
       'Conservées ; clé date -1, délai et retard à NULL, exclues des indicateurs de livraison'
FROM src.orders WHERE order_delivered_customer_date IS NULL
UNION ALL
SELECT 2, '  dont statut « delivered » sans date', count(*),
       'Conservées, mais non considérées comme livrées (délai non mesurable)'
FROM src.orders WHERE order_delivered_customer_date IS NULL AND order_status = 'delivered'
UNION ALL
SELECT 3, 'Commandes annulées avec une date de livraison', count(*),
       'Conservées, non considérées comme livrées (statut prioritaire)'
FROM src.orders WHERE order_delivered_customer_date IS NOT NULL AND order_status <> 'delivered'
UNION ALL
SELECT 4, 'Produits sans catégorie', count(*), 'Conservés ; catégorie « unknown »'
FROM src.products WHERE product_category_name IS NULL
UNION ALL
SELECT 5, 'Produits dont la catégorie n''a pas de traduction', count(*),
       'Conservés ; traduction ajoutée dans l''ETL (2 catégories)'
FROM src.products p LEFT JOIN src.category_translation t USING (product_category_name)
WHERE p.product_category_name IS NOT NULL AND t.product_category_name IS NULL
UNION ALL
SELECT 6, 'Commandes avec plusieurs avis', count(*),
       'On garde l''avis répondu le plus récemment ; les autres vont en rejet'
FROM (SELECT 1 FROM src.order_reviews GROUP BY order_id HAVING count(*) > 1) x
UNION ALL
SELECT 7, 'Commandes sans avis', count(*), 'Conservées ; note à NULL, exclues des moyennes'
FROM src.orders o WHERE NOT EXISTS (SELECT 1 FROM src.order_reviews r WHERE r.order_id = o.order_id)
UNION ALL
SELECT 8, 'Commandes : montant payé différent de prix + port (écart > 0,01)', count(*),
       'Conservées ; le CA est calculé sur les prix, jamais sur les paiements'
FROM (SELECT order_id, sum(staging.nombre(price) + staging.nombre(freight_value)) AS du
      FROM src.order_items GROUP BY 1) i
JOIN (SELECT order_id, sum(staging.nombre(payment_value)) AS paye
      FROM src.order_payments GROUP BY 1) p USING (order_id)
WHERE abs(paye - du) > 0.01
UNION ALL
SELECT 9, 'Commandes sans aucun article', count(*),
       'Rejetées : aucun prix, hors du grain de la table de faits'
FROM src.orders o WHERE NOT EXISTS (SELECT 1 FROM src.order_items i WHERE i.order_id = o.order_id)
UNION ALL
SELECT 10, 'Paiements de mode « not_defined »', count(*), 'Rejetés (montant nul)'
FROM src.order_payments WHERE payment_type = 'not_defined'
UNION ALL
SELECT 11, 'Paiements avec 0 échéance', count(*), 'Corrigés à 1 échéance'
FROM src.order_payments WHERE payment_installments = '0'
UNION ALL
SELECT 12, 'Commandes remises au transporteur avant l''achat', count(*),
       'Conservées ; cette date n''entre dans aucun indicateur'
FROM src.orders WHERE order_delivered_carrier_date::timestamp < order_purchase_timestamp::timestamp;

\echo '--- 2. Qualité des données'
SELECT defaut, nombre, regle FROM staging.qualite ORDER BY ordre;

INSERT INTO staging.commande
SELECT order_id, customer_id, order_status, order_purchase_timestamp::timestamp,
       order_approved_at::timestamp, order_delivered_carrier_date::timestamp,
       order_delivered_customer_date::timestamp, order_estimated_delivery_date::timestamp::date
FROM src.orders;

INSERT INTO staging.rejets (source, cle, motif, ligne)
SELECT 'orders', order_id, 'Commande sans article', to_jsonb(o)
FROM src.orders o
WHERE NOT EXISTS (SELECT 1 FROM src.order_items i WHERE i.order_id = o.order_id);

CREATE TEMP TABLE tmp_avis ON COMMIT DROP AS
SELECT r.*, row_number() OVER (PARTITION BY order_id
           ORDER BY review_answer_timestamp::timestamp DESC NULLS LAST,
                    review_creation_date::timestamp DESC NULLS LAST, review_id) AS rang
FROM src.order_reviews r;

INSERT INTO staging.avis
SELECT order_id, review_id, review_score::smallint,
       review_creation_date::timestamp::date, review_answer_timestamp::timestamp
FROM tmp_avis WHERE rang = 1;

INSERT INTO staging.rejets (source, cle, motif, ligne)
SELECT 'order_reviews', review_id || '/' || order_id, 'Avis plus ancien de la même commande',
       to_jsonb(t) - 'rang'
FROM tmp_avis t WHERE rang > 1;

ANALYZE staging.commande; ANALYZE staging.avis;

CREATE TEMP TABLE tmp_article ON COMMIT DROP AS
SELECT i.*,
       CASE
         WHEN o.order_id   IS NULL THEN 'Commande inconnue'
         WHEN c.customer_id IS NULL THEN 'Client inconnu'
         WHEN p.product_id IS NULL THEN 'Produit inconnu'
         WHEN s.seller_id  IS NULL THEN 'Vendeur inconnu'
         WHEN i.order_item_id IS NULL OR i.order_item_id !~ '^\d{1,4}$' THEN 'Numéro d''article invalide'
         WHEN i.price IS NULL OR i.price !~ '^\d+(\.\d+)?$' OR i.price ~ '^0+(\.0+)?$'
                                   THEN 'Prix absent, nul ou invalide'
         WHEN i.freight_value IS NULL OR i.freight_value !~ '^\d+(\.\d+)?$'
                                   THEN 'Frais de port absents ou invalides'
         WHEN row_number() OVER (PARTITION BY i.order_id, i.order_item_id) > 1
                                   THEN 'Article en double'
       END AS motif
FROM src.order_items i
LEFT JOIN staging.commande o ON o.order_id = i.order_id
LEFT JOIN src.customers c    ON c.customer_id = o.customer_id
LEFT JOIN src.products p     ON p.product_id = i.product_id
LEFT JOIN src.sellers s      ON s.seller_id = i.seller_id;

INSERT INTO staging.rejets (source, cle, motif, ligne)
SELECT 'order_items', concat_ws('/', order_id, order_item_id), motif, to_jsonb(t) - 'motif'
FROM tmp_article t WHERE motif IS NOT NULL;

ANALYZE tmp_article;

INSERT INTO staging.rejets (source, cle, motif, ligne)
SELECT 'order_payments', order_id || '/' || payment_sequential,
       CASE WHEN payment_type = 'not_defined' THEN 'Mode de paiement non défini'
            ELSE 'Commande inconnue' END, to_jsonb(p)
FROM src.order_payments p
WHERE payment_type = 'not_defined'
   OR NOT EXISTS (SELECT 1 FROM staging.commande o WHERE o.order_id = p.order_id);

INSERT INTO dw.dim_date (date_key, nom_mois, annee_mois, nom_jour)
VALUES (-1, 'Non renseigné', 'Non renseigné', 'Non renseigné');
INSERT INTO dw.dim_date
SELECT to_char(j, 'YYYYMMDD')::int, j::date, extract(year FROM j), extract(quarter FROM j),
       extract(month FROM j),
       (ARRAY['Janvier','Février','Mars','Avril','Mai','Juin','Juillet','Août','Septembre',
              'Octobre','Novembre','Décembre'])[extract(month FROM j)::int],
       to_char(j, 'YYYY-MM'), date_trunc('month', j)::date,
       extract(week FROM j), extract(isodow FROM j),
       (ARRAY['Lundi','Mardi','Mercredi','Jeudi','Vendredi','Samedi','Dimanche'])
           [extract(isodow FROM j)::int],
       extract(isodow FROM j) >= 6
FROM generate_series(timestamp '2016-01-01', timestamp '2018-12-31', interval '1 day') j;

INSERT INTO dw.dim_geographie (geo_key, ville, etat, nom_etat, region)
VALUES (-1, 'Inconnue', '??', 'Inconnu', 'Inconnue');
INSERT INTO dw.dim_geographie (ville, etat, nom_etat, region, latitude, longitude)
SELECT v.ville, v.etat, e.nom_etat, e.region, e.latitude, e.longitude
FROM (SELECT lower(trim(customer_city)) AS ville, customer_state AS etat FROM src.customers
      UNION
      SELECT lower(trim(seller_city)), seller_state FROM src.sellers) v
JOIN staging.ref_etat e ON e.etat = v.etat
ORDER BY v.etat, v.ville;

INSERT INTO dw.dim_client (client_key, customer_unique_id, ville_recente, etat_recent,
                           nb_commandes, est_client_fidele)
VALUES (-1, 'INCONNU', 'Inconnue', '??', 0, false);
INSERT INTO dw.dim_client (customer_unique_id, ville_recente, etat_recent, nb_commandes, est_client_fidele)
SELECT DISTINCT ON (c.customer_unique_id)
       c.customer_unique_id, lower(trim(c.customer_city)), c.customer_state,
       count(*) OVER (PARTITION BY c.customer_unique_id),
       count(*) OVER (PARTITION BY c.customer_unique_id) > 1
FROM src.customers c JOIN staging.commande o USING (customer_id)
ORDER BY c.customer_unique_id, o.ts_achat DESC, o.order_id;

INSERT INTO dw.dim_vendeur (vendeur_key, seller_id, ville, etat) VALUES (-1, 'INCONNU', 'Inconnue', '??');
INSERT INTO dw.dim_vendeur (seller_id, ville, etat)
SELECT seller_id, lower(trim(seller_city)), seller_state FROM src.sellers ORDER BY seller_id;

INSERT INTO dw.dim_produit (produit_key, product_id, categorie_pt, categorie_en)
VALUES (-1, 'INCONNU', 'inconnue', 'unknown');
INSERT INTO dw.dim_produit (product_id, categorie_pt, categorie_en, poids_g, longueur_cm,
                            hauteur_cm, largeur_cm, nb_photos)
SELECT p.product_id, coalesce(p.product_category_name, 'inconnue'),
       CASE WHEN p.product_category_name IS NULL THEN 'unknown'
            ELSE coalesce(t.product_category_name_english, m.en, p.product_category_name) END,
       p.product_weight_g::numeric, p.product_length_cm::numeric, p.product_height_cm::numeric,
       p.product_width_cm::numeric, p.product_photos_qty::smallint
FROM src.products p
LEFT JOIN src.category_translation t USING (product_category_name)
LEFT JOIN (VALUES ('pc_gamer', 'gaming_pc'),
                  ('portateis_cozinha_e_preparadores_de_alimentos',
                   'portable_kitchen_and_food_preparers')) m(pt, en)
       ON m.pt = p.product_category_name
ORDER BY p.product_id;

INSERT INTO dw.dim_statut (statut_key, code_statut, libelle, etape) VALUES (-1, 'unknown', 'Inconnu', 'Inconnue');
INSERT INTO dw.dim_statut (code_statut, libelle, etape) VALUES
 ('created','Créée','En cours'), ('approved','Approuvée','En cours'),
 ('processing','En préparation','En cours'), ('invoiced','Facturée','En cours'),
 ('shipped','Expédiée','En cours'), ('delivered','Livrée','Terminée'),
 ('canceled','Annulée','Échec'), ('unavailable','Indisponible','Échec');

INSERT INTO dw.dim_mode_paiement (mode_key, code_mode, libelle) VALUES (-1, 'unknown', 'Inconnu');
INSERT INTO dw.dim_mode_paiement (code_mode, libelle) VALUES
 ('credit_card','Carte de crédit'), ('boleto','Boleto'), ('voucher','Bon d''achat'),
 ('debit_card','Carte de débit');

ANALYZE dw.dim_client; ANALYZE dw.dim_produit; ANALYZE dw.dim_geographie; ANALYZE dw.dim_vendeur;
ANALYZE dw.dim_date; ANALYZE dw.dim_statut; ANALYZE dw.dim_mode_paiement;

CREATE TEMP TABLE tmp_fk ON COMMIT DROP AS
SELECT conrelid::regclass::text AS nom_table, conname, pg_get_constraintdef(oid) AS definition
FROM pg_constraint WHERE contype = 'f' AND connamespace = 'dw'::regnamespace;
DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT * FROM tmp_fk LOOP
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.nom_table, r.conname);
  END LOOP;
END $$;

INSERT INTO dw.fait_ventes
SELECT a.order_id, a.order_item_id::smallint,
       coalesce(da.date_key, -1), coalesce(dl.date_key, -1),
       coalesce(de.date_key, -1), coalesce(dv.date_key, -1),
       coalesce(cl.client_key, -1), coalesce(ve.vendeur_key, -1), coalesce(pr.produit_key, -1),
       coalesce(gc.geo_key, -1), coalesce(gv.geo_key, -1), coalesce(st.statut_key, -1),
       a.price::numeric, a.freight_value::numeric,
       CASE WHEN l.livree THEN o.ts_livraison::date - o.ts_achat::date END,
       CASE WHEN l.livree THEN o.ts_livraison::date - o.date_estimee END,
       l.livree,
       CASE WHEN l.livree THEN o.ts_livraison::date > o.date_estimee END,
       av.note
FROM tmp_article a
JOIN staging.commande o  ON o.order_id = a.order_id
CROSS JOIN LATERAL (SELECT o.statut = 'delivered' AND o.ts_livraison IS NOT NULL AS livree) l
JOIN src.customers c     ON c.customer_id = o.customer_id
LEFT JOIN staging.avis av       ON av.order_id = a.order_id
LEFT JOIN dw.dim_date da        ON da.date_jour = o.ts_achat::date
LEFT JOIN dw.dim_date dl        ON dl.date_jour = o.ts_livraison::date
LEFT JOIN dw.dim_date de        ON de.date_jour = o.date_estimee
LEFT JOIN dw.dim_date dv        ON dv.date_jour = av.date_avis
LEFT JOIN dw.dim_client cl      ON cl.customer_unique_id = c.customer_unique_id
LEFT JOIN dw.dim_vendeur ve     ON ve.seller_id = a.seller_id
LEFT JOIN dw.dim_produit pr     ON pr.product_id = a.product_id
LEFT JOIN dw.dim_geographie gc  ON gc.ville = lower(trim(c.customer_city)) AND gc.etat = c.customer_state
LEFT JOIN dw.dim_geographie gv  ON gv.ville = ve.ville AND gv.etat = ve.etat
LEFT JOIN dw.dim_statut st      ON st.code_statut = o.statut
WHERE a.motif IS NULL;

INSERT INTO dw.fait_paiements
SELECT p.order_id, p.payment_sequential::smallint, coalesce(d.date_key, -1), coalesce(m.mode_key, -1),
       greatest(p.payment_installments::smallint, 1), p.payment_value::numeric
FROM src.order_payments p
JOIN staging.commande o ON o.order_id = p.order_id
LEFT JOIN dw.dim_date d ON d.date_jour = o.ts_achat::date
LEFT JOIN dw.dim_mode_paiement m ON m.code_mode = p.payment_type
WHERE p.payment_type <> 'not_defined';

DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT * FROM tmp_fk LOOP
    EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s', r.nom_table, r.conname, r.definition);
  END LOOP;
END $$;

ANALYZE dw.fait_ventes; ANALYZE dw.fait_paiements;

CREATE TEMP VIEW preuve_lignes AS
SELECT f.source, f.lues, f.chargees, coalesce(r.n, 0) AS rejetees,
       f.lues = f.chargees + coalesce(r.n, 0) AS equilibre
FROM (
  SELECT 'order_items' AS source, (SELECT count(*) FROM src.order_items) AS lues,
         (SELECT count(*) FROM dw.fait_ventes) AS chargees
  UNION ALL SELECT 'orders', (SELECT count(*) FROM src.orders),
         (SELECT count(DISTINCT order_id) FROM dw.fait_ventes)
  UNION ALL SELECT 'order_payments', (SELECT count(*) FROM src.order_payments),
         (SELECT count(*) FROM dw.fait_paiements)
  UNION ALL SELECT 'order_reviews', (SELECT count(*) FROM src.order_reviews),
         (SELECT count(*) FROM staging.avis)
) f LEFT JOIN (SELECT source, count(*) AS n FROM staging.rejets GROUP BY 1) r USING (source);

CREATE TEMP VIEW preuve_ca AS
SELECT s.ca_source, d.ca_entrepot, r.ca_rejete, s.ca_source - d.ca_entrepot - r.ca_rejete AS ecart
FROM (SELECT sum(staging.nombre(price)) AS ca_source FROM src.order_items) s,
     (SELECT coalesce(sum(staging.nombre(ligne->>'price')), 0) AS ca_rejete
      FROM staging.rejets WHERE source = 'order_items') r,
     (SELECT sum(prix) AS ca_entrepot FROM dw.fait_ventes) d;

\echo '--- 6a. Lignes lues = chargées + rejetées'
SELECT * FROM preuve_lignes;
\echo '--- 6b. Rejets par motif'
SELECT source, motif, count(*) AS nombre FROM staging.rejets GROUP BY 1, 2 ORDER BY 1, 2;
\echo '--- 6c. CA source = CA entrepôt + CA rejeté (0 ici : aucun article rejeté)'
SELECT * FROM preuve_ca;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM preuve_lignes WHERE NOT equilibre) THEN
    RAISE EXCEPTION 'Contrôle échoué : lignes lues <> chargées + rejetées';
  END IF;
  IF (SELECT ecart FROM preuve_ca) IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'Contrôle échoué : CA source <> CA entrepôt + CA rejeté';
  END IF;
  IF EXISTS (SELECT 1 FROM dw.fait_ventes WHERE -1 IN (date_achat_key, date_estimee_key, client_key,
             vendeur_key, produit_key, geo_client_key, geo_vendeur_key, statut_key)) THEN
    RAISE EXCEPTION 'Contrôle échoué : clé de dimension inconnue dans fait_ventes';
  END IF;
END $$;

DROP VIEW preuve_lignes; DROP VIEW preuve_ca;
COMMIT;
\echo 'etl.sql : OK'
