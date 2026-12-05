/* =====================================================================
   FABRIC — Entrepôt WH_Boreal
   Script 19 : domaine RH — vues bronze et couche STAGING
   ---------------------------------------------------------------------
   Nouvelles sources (étape 3) :
     LH_Bronze.dbo.erp_ref_motifmouvement        motifs de mouvement (paie)
     LH_Bronze.dbo.erp_paie_mouvementpersonnel   embauches, mises à pied, rappels, départs
     LH_Bronze.dbo.erp_paie_coutheuressupphebdo  coût des heures supp., DÉJÀ AGRÉGÉ dans l'ERP
                                                 (décision de Pierre : aucun salaire individuel)
     LH_Bronze.dbo.ext_rh_cartes_ccq             fichier Excel de l'équipe RH

   Règles de qualité (dictionnaire des indicateurs RH) :
     1. FIN saisi en novembre ou décembre pour un employé qui n'est pas parti
        (rappelé ensuite, ou encore sans date de départ) = mise à pied : corrigé
        en MAP, avec le code d'origine conservé (traçabilité).
     2. Mouvement d'un employé inconnu ou daté après la date des données : quarantaine.
     3. Cartes CCQ : matricule inconnu, employé parti, date manquante ou ancienne
        carte remplacée : quarantaine, avec la raison. Une seule carte par employé.

   Exécution : SSMS connecté au point de terminaison SQL de WH_Boreal.
   Prérequis : stg.employe et audit.date_reference (script 12) sont chargés.
   ===================================================================== */

/* ------------------------------------------------------------------ BRONZE */
CREATE OR ALTER VIEW bronze.ref_motifmouvement AS SELECT * FROM LH_Bronze.dbo.erp_ref_motifmouvement;
GO
CREATE OR ALTER VIEW bronze.paie_mouvementpersonnel AS SELECT * FROM LH_Bronze.dbo.erp_paie_mouvementpersonnel;
GO
CREATE OR ALTER VIEW bronze.paie_coutheuressupphebdo AS SELECT * FROM LH_Bronze.dbo.erp_paie_coutheuressupphebdo;
GO
CREATE OR ALTER VIEW bronze.ext_rh_cartes_ccq AS SELECT * FROM LH_Bronze.dbo.ext_rh_cartes_ccq;
GO

/* ------------------------------------------------------------------ STAGING RH */
CREATE OR ALTER PROCEDURE stg.usp_charger_rh
AS
BEGIN
    DECLARE @date_ref date = (SELECT MAX(date_ref) FROM audit.date_reference);

    /* 1. Motifs de mouvement */
    DROP TABLE IF EXISTS stg.motif_mouvement;
    CREATE TABLE stg.motif_mouvement AS
    SELECT CAST(TRIM(CodeMotif) AS varchar(3))     AS code_motif,
           CAST(TRIM(Libelle) AS varchar(60))      AS libelle,
           CAST(TRIM(TypeMouvement) AS varchar(10)) AS type_mouvement
    FROM bronze.ref_motifmouvement;

    /* 2. Mouvements de personnel : typage + motif suivant du même employé */
    DROP TABLE IF EXISTS stg.mouvement_tmp;
    CREATE TABLE stg.mouvement_tmp AS
    SELECT CAST(m.MouvementID AS int)       AS mouvement_id,
           CAST(m.EmployeID AS int)         AS employe_id,
           CAST(m.DateMouvement AS date)    AS date_mouvement,
           CAST(TRIM(m.CodeMotif) AS varchar(3)) AS code_motif_source,
           CAST(LEAD(TRIM(m.CodeMotif)) OVER (PARTITION BY m.EmployeID
                                              ORDER BY m.DateMouvement, m.MouvementID) AS varchar(3)) AS motif_suivant,
           CAST(m.ModifiedAt AS datetime2(6)) AS modified_at
    FROM bronze.paie_mouvementpersonnel m;

    DROP TABLE IF EXISTS stg.rejet_mouvement_personnel;
    CREATE TABLE stg.rejet_mouvement_personnel AS
    SELECT t.mouvement_id, t.employe_id, t.date_mouvement, t.code_motif_source,
           CAST(CASE WHEN e.employe_id IS NULL THEN 'Employé inconnu'
                     WHEN t.date_mouvement > @date_ref THEN 'Date après la date des données'
                END AS varchar(60)) AS raison_rejet,
           CAST(SYSDATETIME() AS datetime2(6)) AS rejete_le
    FROM stg.mouvement_tmp t
    LEFT JOIN stg.employe e ON e.employe_id = t.employe_id
    WHERE e.employe_id IS NULL OR t.date_mouvement > @date_ref;

    DROP TABLE IF EXISTS stg.mouvement_personnel;
    CREATE TABLE stg.mouvement_personnel AS
    SELECT t.mouvement_id, t.employe_id, t.date_mouvement,
           CAST(CASE WHEN t.code_motif_source = 'FIN'
                      AND MONTH(t.date_mouvement) IN (11, 12)
                      AND (t.motif_suivant = 'RAP' OR (t.motif_suivant IS NULL AND e.date_depart IS NULL))
                     THEN 'MAP' ELSE t.code_motif_source END AS varchar(3)) AS code_motif,
           t.code_motif_source,
           CAST(CASE WHEN t.code_motif_source = 'FIN'
                      AND MONTH(t.date_mouvement) IN (11, 12)
                      AND (t.motif_suivant = 'RAP' OR (t.motif_suivant IS NULL AND e.date_depart IS NULL))
                     THEN 1 ELSE 0 END AS bit) AS est_corrige,
           t.modified_at
    FROM stg.mouvement_tmp t
    JOIN stg.employe e ON e.employe_id = t.employe_id
    WHERE t.date_mouvement <= @date_ref;

    DROP TABLE IF EXISTS stg.mouvement_tmp;

    /* 3. Coût des heures supplémentaires (déjà agrégé par semaine, division et métier) */
    DROP TABLE IF EXISTS stg.cout_heures_supp_hebdo;
    CREATE TABLE stg.cout_heures_supp_hebdo AS
    SELECT CAST(SemaineDebut AS date)            AS semaine_debut,
           CAST(DivisionID AS int)               AS division_id,
           CAST(MetierID AS int)                 AS metier_id,
           CAST(HeuresSupp AS decimal(12,2))     AS heures_supp,
           CAST(CoutHeuresSupp AS decimal(14,2)) AS cout_heures_supp,
           CAST(NbEmployes AS int)               AS nb_employes
    FROM bronze.paie_coutheuressupphebdo
    WHERE SemaineDebut <= @date_ref;

    /* 4. Cartes CCQ : rapprochement avec les employés, puis une seule carte par employé */
    DROP TABLE IF EXISTS stg.carte_tmp;
    CREATE TABLE stg.carte_tmp AS
    SELECT CAST(TRIM(c.matricule) AS varchar(10)) AS matricule,
           e.employe_id,
           e.date_depart,
           CAST(TRIM(c.no_carte) AS varchar(20))  AS no_carte,
           CAST(c.date_emission AS date)          AS date_emission,
           CAST(c.date_expiration AS date)        AS date_expiration,
           CAST(TRIM(c.remarque) AS varchar(60))  AS remarque,
           ROW_NUMBER() OVER (PARTITION BY TRIM(c.matricule)
                              ORDER BY CASE WHEN c.date_expiration IS NULL THEN 1 ELSE 0 END,
                                       c.date_expiration DESC) AS rang
    FROM bronze.ext_rh_cartes_ccq c
    LEFT JOIN stg.employe e ON e.matricule = TRIM(c.matricule);

    DROP TABLE IF EXISTS stg.rejet_carte_ccq;
    CREATE TABLE stg.rejet_carte_ccq AS
    SELECT matricule, no_carte, date_expiration, remarque,
           CAST(CASE WHEN employe_id IS NULL THEN 'Matricule inconnu'
                     WHEN date_depart IS NOT NULL THEN 'Employé parti'
                     WHEN date_expiration IS NULL THEN 'Date d''expiration manquante'
                     WHEN rang > 1 THEN 'Ancienne carte remplacée'
                END AS varchar(60)) AS raison_rejet,
           CAST(SYSDATETIME() AS datetime2(6)) AS rejete_le
    FROM stg.carte_tmp
    WHERE employe_id IS NULL OR date_depart IS NOT NULL OR date_expiration IS NULL OR rang > 1;

    DROP TABLE IF EXISTS stg.carte_ccq;
    CREATE TABLE stg.carte_ccq AS
    SELECT employe_id, matricule, no_carte, date_emission, date_expiration,
           CAST(DATEDIFF(day, @date_ref, date_expiration) AS int) AS jours_restants  -- calculé avec la date des données, jamais TODAY()
    FROM stg.carte_tmp
    WHERE employe_id IS NOT NULL AND date_depart IS NULL AND date_expiration IS NOT NULL AND rang = 1;

    DROP TABLE IF EXISTS stg.carte_tmp;
END
GO

/* ------------------------------------------------------------------ VÉRIFICATIONS
EXEC stg.usp_charger_rh;

-- 1. Les motifs après correction (FIN corrigés en MAP)
SELECT code_motif_source, code_motif, est_corrige, COUNT(*) AS nb
FROM stg.mouvement_personnel
GROUP BY code_motif_source, code_motif, est_corrige
ORDER BY code_motif_source, code_motif;

-- 2. Les quarantaines
SELECT 'mouvement' AS domaine, raison_rejet, COUNT(*) AS nb FROM stg.rejet_mouvement_personnel GROUP BY raison_rejet
UNION ALL
SELECT 'carte CCQ', raison_rejet, COUNT(*) FROM stg.rejet_carte_ccq GROUP BY raison_rejet;

-- 3. Les cartes à renouveler (attendu : 17 expirées et 46 dans 90 jours, avant exclusions)
SELECT SUM(CASE WHEN jours_restants < 0 THEN 1 ELSE 0 END)                       AS expirees,
       SUM(CASE WHEN jours_restants BETWEEN 0 AND 90 THEN 1 ELSE 0 END)          AS a_renouveler_90j,
       COUNT(*)                                                                  AS cartes_valides
FROM stg.carte_ccq;

-- 4. Le coût : total et cases à risque de ré-identification (moins de 3 employés)
SELECT COUNT(*) AS nb_lignes,
       SUM(cout_heures_supp) AS cout_total,
       SUM(CASE WHEN nb_employes < 3 THEN 1 ELSE 0 END) AS cases_moins_de_3_employes
FROM stg.cout_heures_supp_hebdo;
*/
