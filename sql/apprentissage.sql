WITH paiement AS (
    SELECT p.order_id, max(p.nb_echeances) AS nb_echeances,
           (array_agg(m.code_mode ORDER BY p.montant DESC, p.num_paiement))[1] AS mode_paiement
    FROM dw.fait_paiements p JOIN dw.dim_mode_paiement m USING (mode_key)
    GROUP BY p.order_id),
article AS (
    SELECT DISTINCT ON (f.order_id) f.order_id, p.categorie_en AS categorie, p.poids_g,
           gv.etat AS etat_vendeur, gv.latitude AS lat_v, gv.longitude AS lon_v
    FROM dw.fait_ventes f
    JOIN dw.dim_produit p USING (produit_key)
    JOIN dw.dim_geographie gv ON gv.geo_key = f.geo_vendeur_key
    ORDER BY f.order_id, f.prix DESC, f.order_item_id)
SELECT c.order_id, da.date_jour AS date_achat, dl.date_jour AS date_livraison,
       dv.date_jour AS date_avis, c.note,
       CASE WHEN c.note IS NOT NULL THEN (c.note <= 2)::int END AS mecontent,
       c.delai_livraison_jours, c.retard_jours,
       c.frais_port_total::float8 AS frais_port_total, c.prix_total::float8 AS prix_total,
       c.nb_articles, c.nb_vendeurs, a.categorie,
       coalesce(p.mode_paiement, 'unknown') AS mode_paiement,
       coalesce(p.nb_echeances, 1) AS nb_echeances,
       g.etat AS etat_client, a.etat_vendeur,
       (g.etat = a.etat_vendeur)::int AS meme_etat,

       round((6371 * acos(least(1, sin(radians(g.latitude)) * sin(radians(a.lat_v))
             + cos(radians(g.latitude)) * cos(radians(a.lat_v))
             * cos(radians(g.longitude - a.lon_v)))))::numeric)::float8 AS distance_km,
       a.poids_g::float8 AS poids_g
FROM dw.v_commande c
JOIN article a USING (order_id)
LEFT JOIN paiement p USING (order_id)
JOIN dw.dim_geographie g ON g.geo_key = c.geo_client_key
JOIN dw.dim_date_achat da ON da.date_key = c.date_achat_key
JOIN dw.dim_date_livraison dl ON dl.date_key = c.date_livraison_key
LEFT JOIN dw.dim_date_avis dv ON dv.date_key = c.date_avis_key
WHERE c.est_livree
ORDER BY da.date_jour, c.order_id
