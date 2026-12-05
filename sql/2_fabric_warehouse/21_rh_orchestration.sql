/* =====================================================================
   FABRIC — Entrepôt WH_Boreal
   Script 21 : brancher le domaine RH dans les procédures maîtres
   ---------------------------------------------------------------------
   Le pipeline PL_Boreal_Quotidien appelle déjà stg/dw/gold.usp_charger_tout.
   En ajoutant les procédures RH DANS ces maîtres, le pipeline n'a pas
   besoin d'être modifié : il charge le RH à 3 h dès la prochaine exécution.

   Ordre (dépendances) :
     stg.usp_charger_rh   après stg.employe          (fin du staging)
     dw.usp_charger_rh    après dw.faits             (a besoin de dim_date, fait_heures)
     gold.usp_charger_rh  à la fin du gold           (lit dw.fait_heures, dw.dim_projet)
   ===================================================================== */

CREATE OR ALTER PROCEDURE stg.usp_charger_tout @execution_id varchar(40)
AS
BEGIN
    DECLARE @t datetime2(6);
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_reference;     EXEC audit.usp_journaliser @execution_id, 'stg.reference', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_employe;       EXEC audit.usp_journaliser @execution_id, 'stg.employe', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_client;        EXEC audit.usp_journaliser @execution_id, 'stg.client', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_fournisseur;   EXEC audit.usp_journaliser @execution_id, 'stg.fournisseur', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_projet;        EXEC audit.usp_journaliser @execution_id, 'stg.projet', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_feuille_temps; EXEC audit.usp_journaliser @execution_id, 'stg.feuille_temps', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_achat;         EXEC audit.usp_journaliser @execution_id, 'stg.achat', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_vente;         EXEC audit.usp_journaliser @execution_id, 'stg.vente', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_equipement;    EXEC audit.usp_journaliser @execution_id, 'stg.equipement', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_externes;      EXEC audit.usp_journaliser @execution_id, 'stg.externes', @t;
    SET @t = SYSDATETIME(); EXEC stg.usp_charger_rh;            EXEC audit.usp_journaliser @execution_id, 'stg.rh', @t;          -- NOUVEAU
END
GO

CREATE OR ALTER PROCEDURE dw.usp_charger_tout @execution_id varchar(40)
AS
BEGIN
    DECLARE @t datetime2(6);
    IF NOT EXISTS (SELECT 1 FROM dw.dim_date) EXEC dw.usp_charger_dim_date;
    SET @t = SYSDATETIME(); EXEC dw.usp_charger_dimensions;  EXEC audit.usp_journaliser @execution_id, 'dw.dimensions', @t;
    SET @t = SYSDATETIME(); EXEC dw.usp_charger_dim_employe; EXEC audit.usp_journaliser @execution_id, 'dw.dim_employe (SCD2)', @t;
    SET @t = SYSDATETIME(); EXEC dw.usp_charger_faits;       EXEC audit.usp_journaliser @execution_id, 'dw.faits', @t;
    SET @t = SYSDATETIME(); EXEC dw.usp_charger_rh;          EXEC audit.usp_journaliser @execution_id, 'dw.rh', @t;              -- NOUVEAU
END
GO

CREATE OR ALTER PROCEDURE gold.usp_charger_tout @execution_id varchar(40)
AS
BEGIN
    DECLARE @t datetime2(6);
    SET @t = SYSDATETIME(); EXEC gold.usp_charger_projets;   EXEC audit.usp_journaliser @execution_id, 'gold.projets', @t;
    SET @t = SYSDATETIME(); EXEC gold.usp_charger_divisions; EXEC audit.usp_journaliser @execution_id, 'gold.divisions', @t;
    SET @t = SYSDATETIME(); EXEC gold.usp_charger_finances;  EXEC audit.usp_journaliser @execution_id, 'gold.finances', @t;
    SET @t = SYSDATETIME(); EXEC gold.usp_charger_rh;        EXEC audit.usp_journaliser @execution_id, 'gold.rh', @t;            -- NOUVEAU
END
GO
