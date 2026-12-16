USE [EnterpriseDatalake];
GO
/* =====================================================================
   03  CHECK after Refresh + Seed (02 v2)          SELECT ONLY, safe to run
   Run after: EXEC TecDoc.usp_GovModelVariant_Refresh;
              EXEC TecDoc.usp_GovModelVehicleMap_Seed;
   Expected values come from the 02a precheck of 2026-12-16.
   Output holds counts only (Part 7 lists 20 model keys and VINs: do not
   commit that part's output to a personal repo).
   ===================================================================== */
SET NOCOUNT ON;

/* Part 1. Variants. Expect 35,681 rows, all Pending, 653 conflicts. */
SELECT  COUNT(*)                                            AS Variants,
        SUM(CASE WHEN Status = 'Pending' THEN 1 ELSE 0 END) AS Pending,
        SUM(CAST(IsEngineConflict AS int))                  AS ConflictVariants,
        SUM(CASE WHEN CandidateCount > 0 THEN 1 ELSE 0 END) AS VariantsWithCandidates,   -- expect 3,117
        SUM(CASE WHEN VinsTried > 0 THEN 1 ELSE 0 END)      AS VariantsWithDecodes,      -- expect 3,117
        SUM(CASE WHEN CandidateCount > 1 THEN 1 ELSE 0 END) AS VariantsSeveralCandidates -- expect 794
FROM    TecDoc.GovModelVariant;

/* Part 2. Variant keys vs registration. Expect 0 and 0. */
;WITH Reg AS (
    SELECT DISTINCT CAST(tozeret_cd AS int) AS tozeret_cd, CAST(degem_cd AS int) AS degem_cd,
           CAST(shnat_yitzur AS smallint) AS shnat_yitzur, CAST(sug_degem AS char(1)) AS sug_degem
    FROM   TransportGOV.v_VehicleRegistration
    WHERE  sug_degem IN ('P','M')
)
SELECT  (SELECT COUNT(*) FROM Reg r WHERE NOT EXISTS
            (SELECT 1 FROM TecDoc.GovModelVariant g
             WHERE g.tozeret_cd = r.tozeret_cd AND g.degem_cd = r.degem_cd
               AND g.shnat_yitzur = r.shnat_yitzur AND g.sug_degem = r.sug_degem)) AS RegVariantsMissing,
        (SELECT COUNT(*) FROM TecDoc.GovModelVariant g WHERE NOT EXISTS
            (SELECT 1 FROM Reg r
             WHERE g.tozeret_cd = r.tozeret_cd AND g.degem_cd = r.degem_cd
               AND g.shnat_yitzur = r.shnat_yitzur AND g.sug_degem = r.sug_degem)) AS VariantsNotInReg;

/* Part 3. Map. Expect 7,323 rows, 3,117 variants, 2,460 vehicle types,
   all flags 'N', nothing selected, no confidence yet. */
SELECT  COUNT(*)                                                       AS MapRows,
        COUNT(DISTINCT CONCAT(tozeret_cd,'/',degem_cd,'/',shnat_yitzur,'/',sug_degem)) AS Variants,
        COUNT(DISTINCT LinkageTargetId)                                AS VehicleTypes,
        SUM(CASE WHEN Source = 'SeedNew' THEN 1 ELSE 0 END)            AS SeedNew,
        SUM(CASE WHEN Source = 'SeedOld' THEN 1 ELSE 0 END)            AS SeedOld,
        SUM(CASE WHEN YearMatch <> 'N' OR FuelMatch <> 'N' OR CapacityMatch <> 'N'
                   OR PowerMatch <> 'N' OR ClassMatch <> 'N' THEN 1 ELSE 0 END) AS RowsWithFlags,   -- expect 0
        SUM(CAST(IsSelected AS int))                                   AS Selected,                 -- expect 0
        SUM(CASE WHEN Confidence IS NOT NULL THEN 1 ELSE 0 END)        AS WithConfidence            -- expect 0
FROM    TecDoc.GovModelVehicleMap;

/* Part 4. Decode log. Expect ~3,748 rows, 3,747 distinct VINs, Status OK only,
   1 VIN on two variants. */
SELECT  Status, COUNT(*) AS RowsCnt, COUNT(DISTINCT VIN) AS Vins
FROM    TecDoc.GovModelVinDecode
GROUP BY Status;

SELECT  COUNT(*) AS VinsOnSeveralRows
FROM   (SELECT VIN FROM TecDoc.GovModelVinDecode GROUP BY VIN HAVING COUNT(*) > 1) v;

/* Part 5. Counters on GovModelVariant match the child tables. Expect 0 and 0. */
SELECT  SUM(CASE WHEN g.CandidateCount <> ISNULL(m.Cnt, 0) THEN 1 ELSE 0 END)                       AS CandidateCountMismatch,
        SUM(CASE WHEN g.VinsTried <> CASE WHEN ISNULL(l.Cnt, 0) > 255 THEN 255 ELSE ISNULL(l.Cnt, 0) END
                 THEN 1 ELSE 0 END)                                                                 AS VinsTriedMismatch
FROM    TecDoc.GovModelVariant g
LEFT JOIN (SELECT tozeret_cd, degem_cd, shnat_yitzur, sug_degem, COUNT(*) AS Cnt
           FROM TecDoc.GovModelVehicleMap
           GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem) m
       ON m.tozeret_cd = g.tozeret_cd AND m.degem_cd = g.degem_cd
      AND m.shnat_yitzur = g.shnat_yitzur AND m.sug_degem = g.sug_degem
LEFT JOIN (SELECT tozeret_cd, degem_cd, shnat_yitzur, sug_degem, COUNT(*) AS Cnt
           FROM TecDoc.GovModelVinDecode
           GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem) l
       ON l.tozeret_cd = g.tozeret_cd AND l.degem_cd = g.degem_cd
      AND l.shnat_yitzur = g.shnat_yitzur AND l.sug_degem = g.sug_degem;

/* Part 6. Size of the next steps (budget input).
   6a: getLinkageTargets backfill = seeded vehicle types without details (expect 2,460).
   6b: VIN-decode work still to do, with the approved limits
       (1 VIN per normal variant, up to 3 per conflict variant, one per engine family). */
SELECT  COUNT(DISTINCT m.LinkageTargetId) AS VehicleTypesWithoutDetails
FROM    TecDoc.GovModelVehicleMap m
WHERE   NOT EXISTS (SELECT 1 FROM TecDoc.VehicleTypeDetails d WHERE d.LinkageTargetId = m.LinkageTargetId);

DROP TABLE IF EXISTS #Todo;

SELECT  g.tozeret_cd, g.degem_cd, g.shnat_yitzur, g.sug_degem, g.IsEngineConflict,
        UPPER(LTRIM(RTRIM(r.misgeret))) COLLATE DATABASE_DEFAULT AS VIN,
        NULLIF(LEFT(UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(LTRIM(RTRIM(r.degem_manoa)),
               N' ',N''),N'-',N''),N'.',N''),N'/',N''),N'O',N'0')),3),N'') AS EngineFamily
INTO    #Todo
FROM    TecDoc.GovModelVariant g
JOIN    TransportGOV.v_VehicleRegistration r
        ON  CAST(r.tozeret_cd AS int) = g.tozeret_cd AND CAST(r.degem_cd AS int) = g.degem_cd
        AND CAST(r.shnat_yitzur AS smallint) = g.shnat_yitzur AND CAST(r.sug_degem AS char(1)) = g.sug_degem
WHERE   g.Status = 'Pending' AND g.CandidateCount = 0;

;WITH V AS (
    SELECT  tozeret_cd, degem_cd, shnat_yitzur, sug_degem, IsEngineConflict,
            COUNT(*) AS Cars,
            COUNT(DISTINCT CASE WHEN LEN(VIN) = 17 AND VIN NOT LIKE '%[^0-9A-Z]%' THEN VIN END) AS UsableVins,
            COUNT(DISTINCT CASE WHEN LEN(VIN) = 17 AND VIN NOT LIKE '%[^0-9A-Z]%'
                                THEN ISNULL(EngineFamily, N'~') END)                       AS UsableFamilies
    FROM    #Todo
    GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem, IsEngineConflict
)
SELECT  COUNT(*)                                                         AS VariantsToResolve,      -- expect 32,564
        SUM(Cars)                                                        AS CarsToResolve,
        SUM(CASE WHEN UsableVins = 0 THEN 1 ELSE 0 END)                  AS VariantsNoUsableVin,
        SUM(CASE WHEN UsableVins = 0 THEN Cars ELSE 0 END)               AS CarsNoUsableVin,
        SUM(CASE WHEN UsableVins > 0 AND IsEngineConflict = 0 THEN 1 ELSE 0 END) AS DecodesNormal,
        SUM(CASE WHEN UsableVins > 0 AND IsEngineConflict = 1
                 THEN CASE WHEN UsableFamilies > 3 THEN 3 ELSE UsableFamilies END ELSE 0 END) AS DecodesConflictMax,
        SUM(CASE WHEN UsableVins > 0 AND Cars >= 10 AND IsEngineConflict = 0 THEN 1 ELSE 0 END)
      + SUM(CASE WHEN UsableVins > 0 AND Cars >= 10 AND IsEngineConflict = 1
                 THEN CASE WHEN UsableFamilies > 3 THEN 3 ELSE UsableFamilies END ELSE 0 END) AS DecodesMax_Variants10PlusCars,
        SUM(CASE WHEN UsableVins > 0 AND Cars >= 10 THEN Cars ELSE 0 END) AS Cars_Variants10PlusCars
FROM    V;

/* Pilot size: the top 500 variants by cars */
;WITH V AS (
    SELECT  tozeret_cd, degem_cd, shnat_yitzur, sug_degem, IsEngineConflict, COUNT(*) AS Cars,
            COUNT(DISTINCT CASE WHEN LEN(VIN) = 17 AND VIN NOT LIKE '%[^0-9A-Z]%'
                                THEN ISNULL(EngineFamily, N'~') END) AS UsableFamilies
    FROM    #Todo
    GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem, IsEngineConflict
), Top500 AS (
    SELECT TOP (500) * FROM V WHERE UsableFamilies > 0 ORDER BY Cars DESC
)
SELECT  COUNT(*) AS PilotVariants, SUM(Cars) AS PilotCars,
        SUM(CASE WHEN IsEngineConflict = 1 THEN CASE WHEN UsableFamilies > 3 THEN 3 ELSE UsableFamilies END
                 ELSE 1 END) AS PilotDecodesMax
FROM    Top500;

DROP TABLE IF EXISTS #Todo;

/* Part 7. Work-list procedure smoke test (read only, makes no TecDoc calls).
   Shows model keys and VINs: look, but do not commit this output. */
EXEC TecDoc.usp_GovModelVariant_GetToResolve @MaxVariants = 20;
