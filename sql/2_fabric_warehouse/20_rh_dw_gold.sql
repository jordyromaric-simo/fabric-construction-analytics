/* =====================================================================
   FABRIC — Entrepôt WH_Boreal
   Script 20 : domaine RH — couches DW (étoile) et GOLD
   ---------------------------------------------------------------------
   Prérequis : scripts 12, 14 et 19 exécutés (stg.employe, stg.metier,
   dw.dim_date, dw.fait_heures, dw.dim_projet, stg.*_rh chargés).

   DW
     dw.dim_metier                 les métiers
     dw.dim_motif                  les motifs + la CATÉGORIE décidée par Nathalie
     dw.fait_mouvement_personnel   un mouvement par ligne ; règle de bascule du 30 juin
     dw.fait_effectif_mensuel      INSTANTANÉ : un employé non parti × une fin de mois
     dw.fait_carte_ccq             une carte en vigueur par employé, avec son statut
   GOLD (ce que lit le modèle SM_RH)
     gold.rh_dim_employe           employés SANS taux horaire (décision de Pierre)
     gold.rh_heures_hebdo          heures par employé et par semaine, SANS coût
     gold.rh_cout_heures_supp_hebdo coût agrégé + indicateur de case sensible (< 3 employés)
     gold.rh_retention_cohorte     un ouvrier × sa saison d'embauche, est_revenu = 1 ou 0

   Toutes les tables sont créées une fois, puis vidées et rechargées
   (TRUNCATE + INSERT), comme dans les scripts 14 et 15 : le modèle
   Direct Lake garde ainsi les mêmes tables d'un chargement à l'autre.
   ===================================================================== */

/* ================================================================== DDL */
IF OBJECT_ID('dw.dim_metier') IS NULL
CREATE TABLE dw.dim_metier (metier_id int NOT NULL, code_metier varchar(5) NOT NULL, nom_metier varchar(100) NOT NULL,
    categorie varchar(20) NOT NULL, est_syndique bit NOT NULL);

IF OBJECT_ID('dw.dim_motif') IS NULL
CREATE TABLE dw.dim_motif (code_motif varchar(3) NOT NULL, libelle varchar(80) NOT NULL, type_mouvement varchar(10) NOT NULL,
    categorie varchar(20) NOT NULL, est_depart bit NOT NULL, ordre int NOT NULL);

IF OBJECT_ID('dw.fait_mouvement_personnel') IS NULL
CREATE TABLE dw.fait_mouvement_personnel (date_key int NOT NULL, [date] date NOT NULL, mouvement_id int NOT NULL,
    employe_id int NOT NULL, division_id int NOT NULL, metier_id int NOT NULL, code_motif varchar(3) NOT NULL,
    code_motif_source varchar(3) NOT NULL, est_corrige bit NOT NULL, date_bascule date NULL);

IF OBJECT_ID('dw.fait_effectif_mensuel') IS NULL
CREATE TABLE dw.fait_effectif_mensuel (date_key int NOT NULL, [date] date NOT NULL, employe_id int NOT NULL,
    division_id int NOT NULL, metier_id int NOT NULL, statut varchar(15) NOT NULL);

IF OBJECT_ID('dw.fait_carte_ccq') IS NULL
CREATE TABLE dw.fait_carte_ccq (employe_id int NOT NULL, division_id int NOT NULL, metier_id int NOT NULL,
    no_carte varchar(20) NOT NULL, date_emission date NULL, date_expiration date NOT NULL, date_key_expiration int NOT NULL,
    jours_restants int NOT NULL, statut_carte varchar(20) NOT NULL, statut_ordre int NOT NULL, date_ref date NOT NULL);

IF OBJECT_ID('gold.rh_dim_employe') IS NULL
CREATE TABLE gold.rh_dim_employe (employe_id int NOT NULL, matricule varchar(10) NOT NULL, nom_complet varchar(170) NOT NULL,
    code_metier varchar(5) NOT NULL, nom_metier varchar(100) NOT NULL, type_employe varchar(10) NOT NULL,
    division_id int NOT NULL, type_emploi varchar(15) NULL, date_embauche date NULL, date_depart date NULL,
    contremaitre varchar(170) NULL);

IF OBJECT_ID('gold.rh_heures_hebdo') IS NULL
CREATE TABLE gold.rh_heures_hebdo (semaine_debut date NOT NULL, employe_id int NOT NULL, division_id int NOT NULL,
    metier_id int NOT NULL, heures_reg decimal(10,2) NOT NULL, heures_supp decimal(10,2) NOT NULL, heures_total decimal(10,2) NOT NULL);

IF OBJECT_ID('gold.rh_cout_heures_supp_hebdo') IS NULL
CREATE TABLE gold.rh_cout_heures_supp_hebdo (semaine_debut date NOT NULL, division_id int NOT NULL, metier_id int NOT NULL,
    heures_supp decimal(12,2) NOT NULL, cout_heures_supp decimal(14,2) NOT NULL, nb_employes int NOT NULL, est_case_sensible bit NOT NULL);

IF OBJECT_ID('gold.rh_retention_cohorte') IS NULL
CREATE TABLE gold.rh_retention_cohorte (employe_id int NOT NULL, saison_embauche int NOT NULL, division_id int NOT NULL,
    metier_id int NOT NULL, est_revenu int NOT NULL);   -- int (et non bit) : AVERAGE(est_revenu) donne directement le taux
GO

/* ================================================================== DW */
CREATE OR ALTER PROCEDURE dw.usp_charger_rh
AS
BEGIN
    DECLARE @date_ref date = (SELECT MAX(date_ref) FROM audit.date_reference);

    /* ---- Métiers */
    TRUNCATE TABLE dw.dim_metier;
    INSERT INTO dw.dim_metier
    SELECT metier_id, code_metier, nom_metier, categorie, est_syndique FROM stg.metier;

    /* ---- Motifs : la catégorie est une RÈGLE D'ANALYSE (Nathalie), pas une donnée de l'ERP */
    TRUNCATE TABLE dw.dim_motif;
    INSERT INTO dw.dim_motif
    SELECT code_motif, libelle, type_mouvement,
           CASE code_motif WHEN 'EMB' THEN 'Entrée'      WHEN 'RAP' THEN 'Entrée'
                           WHEN 'MAP' THEN 'Temporaire'  WHEN 'DEM' THEN 'Volontaire'
                           WHEN 'CON' THEN 'Involontaire' WHEN 'RET' THEN 'Involontaire'
                           ELSE 'Non précisé' END,
           CASE WHEN code_motif IN ('DEM', 'CON', 'RET', 'FIN') THEN 1 ELSE 0 END,
           CASE code_motif WHEN 'EMB' THEN 1 WHEN 'RAP' THEN 2 WHEN 'MAP' THEN 3 WHEN 'DEM' THEN 4
                           WHEN 'CON' THEN 5 WHEN 'RET' THEN 6 ELSE 8 END
    FROM stg.motif_mouvement
    UNION ALL
    SELECT 'NRA', 'Mise à pied non rappelée au 30 juin', 'Sortie', 'Involontaire', 1, 7;

    /* ---- Mouvements : règle de bascule du dictionnaire
       Une MAP d'avril à décembre bascule au 30 juin de l'année suivante ;
       une MAP de janvier à mars, au 30 juin de la même année.
       Sans rappel à cette date (et si la date est passée) : départ involontaire (NRA),
       daté du jour de la mise à pied.                                            */
    TRUNCATE TABLE dw.fait_mouvement_personnel;
    INSERT INTO dw.fait_mouvement_personnel
    SELECT YEAR(m.date_mouvement) * 10000 + MONTH(m.date_mouvement) * 100 + DAY(m.date_mouvement),
           m.date_mouvement, m.mouvement_id, m.employe_id, e.division_id, e.metier_id,
           CASE WHEN m.code_motif = 'MAP' AND m.date_bascule <= @date_ref
                 AND (m.date_suivante IS NULL OR m.date_suivante > m.date_bascule)
                THEN 'NRA' ELSE m.code_motif END,
           m.code_motif_source, m.est_corrige, m.date_bascule
    FROM (SELECT s.*,
                 LEAD(s.date_mouvement) OVER (PARTITION BY s.employe_id ORDER BY s.date_mouvement, s.mouvement_id) AS date_suivante,
                 CASE WHEN s.code_motif = 'MAP'
                      THEN DATEFROMPARTS(YEAR(s.date_mouvement) + CASE WHEN MONTH(s.date_mouvement) >= 4 THEN 1 ELSE 0 END, 6, 30)
                 END AS date_bascule
          FROM stg.mouvement_personnel s) m
    JOIN stg.employe e ON e.employe_id = m.employe_id;

    /* ---- Effectif : une photo à chaque fin de mois (instantané périodique, semi-additif)
       Statut = dernier mouvement à cette date. Une MAP non rappelée reste « Mis à pied »
       jusqu'à sa date de bascule, puis l'employé est parti (il disparaît de la photo). */
    TRUNCATE TABLE dw.fait_effectif_mensuel;
    INSERT INTO dw.fait_effectif_mensuel
    SELECT YEAR(fin_mois) * 10000 + MONTH(fin_mois) * 100 + DAY(fin_mois), fin_mois, employe_id, division_id, metier_id, statut
    FROM (SELECT fin_mois, employe_id, division_id, metier_id,
                 CASE WHEN code_motif IN ('EMB', 'RAP') THEN 'Actif'
                      WHEN code_motif = 'MAP' THEN 'Mis à pied'
                      WHEN code_motif = 'NRA' AND date_bascule > fin_mois THEN 'Mis à pied'
                 END AS statut
          FROM (SELECT fi.[date] AS fin_mois, f.employe_id, f.division_id, f.metier_id, f.code_motif, f.date_bascule,
                       ROW_NUMBER() OVER (PARTITION BY fi.[date], f.employe_id ORDER BY f.[date] DESC, f.mouvement_id DESC) AS rn
                FROM dw.dim_date fi
                JOIN dw.fait_mouvement_personnel f ON f.[date] <= fi.[date]
                WHERE fi.[date] = EOMONTH(fi.[date]) AND fi.[date] BETWEEN '2019-01-31' AND @date_ref) dernier
          WHERE rn = 1) statuts
    WHERE statut IS NOT NULL;

    /* ---- Cartes CCQ : statut calculé à la date des données (jamais TODAY()) */
    TRUNCATE TABLE dw.fait_carte_ccq;
    INSERT INTO dw.fait_carte_ccq
    SELECT c.employe_id, e.division_id, e.metier_id, c.no_carte, c.date_emission, c.date_expiration,
           YEAR(c.date_expiration) * 10000 + MONTH(c.date_expiration) * 100 + DAY(c.date_expiration),
           c.jours_restants,
           CASE WHEN c.jours_restants < 0   THEN 'Expirée'
                WHEN c.jours_restants <= 30 THEN '30 j ou moins'
                WHEN c.jours_restants <= 60 THEN '31 à 60 j'
                WHEN c.jours_restants <= 90 THEN '61 à 90 j'
                ELSE 'Plus de 90 j' END,
           CASE WHEN c.jours_restants < 0   THEN 1
                WHEN c.jours_restants <= 30 THEN 2
                WHEN c.jours_restants <= 60 THEN 3
                WHEN c.jours_restants <= 90 THEN 4
                ELSE 5 END,
           @date_ref
    FROM stg.carte_ccq c
    JOIN stg.employe e ON e.employe_id = c.employe_id;
END
GO

/* ================================================================== GOLD */
CREATE OR ALTER PROCEDURE gold.usp_charger_rh
AS
BEGIN
    DECLARE @date_ref date = (SELECT MAX(date_ref) FROM audit.date_reference);

    /* ---- Employés, SANS taux horaire, avec le contremaître à prévenir */
    TRUNCATE TABLE gold.rh_dim_employe;
    INSERT INTO gold.rh_dim_employe
    SELECT e.employe_id, e.matricule, CONCAT(e.prenom, ' ', e.nom), m.code_metier, m.nom_metier,
           CASE WHEN m.categorie = 'Chantier' THEN 'Ouvrier' ELSE 'Bureau' END,
           e.division_id, e.type_emploi, e.date_embauche, e.date_depart,
           CASE WHEN s.employe_id IS NOT NULL THEN CONCAT(s.prenom, ' ', s.nom) END
    FROM stg.employe e
    JOIN stg.metier m ON m.metier_id = e.metier_id
    LEFT JOIN stg.employe s ON s.employe_id = e.superviseur_id;

    /* ---- Heures par employé et par semaine : la division est celle du CHANTIER
       (règle de conception), et aucune colonne de coût ne quitte le DW. */
    TRUNCATE TABLE gold.rh_heures_hebdo;
    INSERT INTO gold.rh_heures_hebdo
    SELECT d.debut_semaine, h.employe_id,
           CASE WHEN h.projet_id <> -1 AND p.division_id IS NOT NULL THEN p.division_id ELSE h.division_employe_id END,
           e.metier_id,
           SUM(h.heures_reg), SUM(h.heures_supp), SUM(h.heures_total)
    FROM dw.fait_heures h
    JOIN dw.dim_date d    ON d.date_key = h.date_key
    JOIN stg.employe e    ON e.employe_id = h.employe_id
    LEFT JOIN dw.dim_projet p ON p.projet_id = h.projet_id
    GROUP BY d.debut_semaine, h.employe_id,
             CASE WHEN h.projet_id <> -1 AND p.division_id IS NOT NULL THEN p.division_id ELSE h.division_employe_id END,
             e.metier_id;

    /* ---- Coût des heures supp. : déjà agrégé dans l'ERP ; on signale les cases sensibles */
    TRUNCATE TABLE gold.rh_cout_heures_supp_hebdo;
    INSERT INTO gold.rh_cout_heures_supp_hebdo
    SELECT semaine_debut, division_id, metier_id, heures_supp, cout_heures_supp, nb_employes,
           CASE WHEN nb_employes < 3 THEN 1 ELSE 0 END
    FROM stg.cout_heures_supp_hebdo;

    /* ---- Rétention par cohorte : ouvriers embauchés une saison N,
       revenus = actifs à au moins une fin de mois entre le 30 avril et le 31 décembre de N+1.
       (Un ouvrier mis à pied puis rappelé est donc « revenu » : règle à confirmer par Nathalie.)
       Seules les cohortes dont la saison suivante a commencé sont calculées. */
    TRUNCATE TABLE gold.rh_retention_cohorte;
    INSERT INTO gold.rh_retention_cohorte
    SELECT f.employe_id, YEAR(f.[date]), f.division_id, f.metier_id,
           CASE WHEN EXISTS (SELECT 1 FROM dw.fait_effectif_mensuel x
                             WHERE x.employe_id = f.employe_id AND x.statut = 'Actif'
                               AND x.[date] BETWEEN DATEFROMPARTS(YEAR(f.[date]) + 1, 4, 30)
                                               AND DATEFROMPARTS(YEAR(f.[date]) + 1, 12, 31))
                THEN 1 ELSE 0 END
    FROM dw.fait_mouvement_personnel f
    JOIN dw.dim_metier m ON m.metier_id = f.metier_id
    WHERE f.code_motif = 'EMB'
      AND m.categorie = 'Chantier'
      AND YEAR(f.[date]) BETWEEN 2019 AND YEAR(@date_ref) - 1;
END
GO

/* ================================================================== VÉRIFICATIONS
EXEC dw.usp_charger_rh;
EXEC gold.usp_charger_rh;

-- 1. Les mouvements par motif final (les NRA viennent de la règle du 30 juin)
SELECT f.code_motif, d.categorie, COUNT(*) AS nb
FROM dw.fait_mouvement_personnel f JOIN dw.dim_motif d ON d.code_motif = f.code_motif
GROUP BY f.code_motif, d.categorie ORDER BY f.code_motif;

-- 2. L'effectif à la dernière fin de mois, par statut
SELECT [date], statut, COUNT(*) AS nb
FROM dw.fait_effectif_mensuel
WHERE [date] = (SELECT MAX([date]) FROM dw.fait_effectif_mensuel)
GROUP BY [date], statut;

-- 3. La rétention par cohorte
SELECT saison_embauche, COUNT(*) AS ouvriers_embauches, SUM(est_revenu) AS revenus,
       CAST(AVG(CAST(est_revenu AS decimal(5,2))) * 100 AS decimal(5,1)) AS retention_pct
FROM gold.rh_retention_cohorte
GROUP BY saison_embauche ORDER BY saison_embauche;

-- 4. Les cartes par statut
SELECT statut_carte, COUNT(*) AS nb FROM dw.fait_carte_ccq GROUP BY statut_carte, statut_ordre ORDER BY statut_ordre;

-- 5. Taux d'heures supp. des 4 dernières semaines (à comparer avec la page 4 du rapport Boréal)
SELECT CAST(SUM(heures_supp) / NULLIF(SUM(heures_total), 0) * 100 AS decimal(5,2)) AS taux_heures_supp_pct
FROM gold.rh_heures_hebdo
WHERE semaine_debut > DATEADD(week, -4, (SELECT MAX(date_ref) FROM audit.date_reference));
*/
