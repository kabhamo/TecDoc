USE [EnterpriseDatalake];
GO
/* =====================================================================
   02a  PRECHECK for 02_GovModel_feed_procs.sql      SELECT ONLY, safe to run
   Writes nothing (temp tables in tempdb only). Run before creating /
   executing usp_GovModelVariant_Refresh and usp_GovModelVehicleMap_Seed.
   Each part answers one question the procedures assume.
   ===================================================================== */
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;  -- read-only profiling, avoid blocking loaders

/* ---------------------------------------------------------------------
   Part 1. Types and collations of every column the procedures read.
   Look for: VIN / misgeret collations that differ (=> "Cannot resolve the
   collation conflict" in the seed's UNION ALL and JOIN), CarId not int.
   --------------------------------------------------------------------- */
SELECT  TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, DATA_TYPE,
        CHARACTER_MAXIMUM_LENGTH, COLLATION_NAME
FROM    INFORMATION_SCHEMA.COLUMNS
WHERE  (TABLE_SCHEMA = 'TransportGOV' AND TABLE_NAME = 'v_VehicleRegistration'
        AND COLUMN_NAME IN ('tozeret_cd','degem_cd','shnat_yitzur','sug_degem','degem_manoa','misgeret'))
   OR  (TABLE_SCHEMA = 'TecDoc' AND TABLE_NAME IN ('EngineVinMappings','VinEngineMapping')
        AND COLUMN_NAME IN ('VIN','CarId','InsertedAt','CreatedDate'))
ORDER BY TABLE_NAME, COLUMN_NAME;

/* ---------------------------------------------------------------------
   Part 2. Registration values that would break the CASTs in proc 1.
   Expect 0 in every *_NotNumeric / *_TooLong column.
   --------------------------------------------------------------------- */
SELECT  COUNT(*) AS Cars,
        SUM(CASE WHEN TRY_CAST(tozeret_cd   AS int)      IS NULL THEN 1 ELSE 0 END) AS tozeret_NotNumeric,
        SUM(CASE WHEN TRY_CAST(degem_cd     AS int)      IS NULL THEN 1 ELSE 0 END) AS degem_NotNumeric,
        SUM(CASE WHEN TRY_CAST(shnat_yitzur AS smallint) IS NULL THEN 1 ELSE 0 END) AS shnat_NotNumeric,
        SUM(CASE WHEN LEN(sug_degem) > 1                         THEN 1 ELSE 0 END) AS sug_degem_TooLong,
        SUM(CASE WHEN misgeret IS NULL OR LTRIM(RTRIM(misgeret)) = '' THEN 1 ELSE 0 END) AS VinEmpty
FROM    TransportGOV.v_VehicleRegistration;

SELECT  sug_degem, COUNT(*) AS Cars          -- proc 1 keeps P and M only
FROM    TransportGOV.v_VehicleRegistration
GROUP BY sug_degem
ORDER BY Cars DESC;

/* ---------------------------------------------------------------------
   Part 3. How earlier FAILED decodes are stored in the two VIN tables.
   The seed keeps CarId > 0 only; if failures are stored (CarId 0 / NULL /
   negative) they are not logged and would be paid for again.
   --------------------------------------------------------------------- */
SELECT  'EngineVinMappings' AS SourceTable,
        CASE WHEN CarId IS NULL THEN 'NULL' WHEN CarId = 0 THEN '0'
             WHEN CarId < 0 THEN '<0' ELSE '>0' END AS CarIdBucket,
        COUNT(*) AS RowsCnt, COUNT(DISTINCT VIN) AS Vins
FROM    TecDoc.EngineVinMappings
GROUP BY CASE WHEN CarId IS NULL THEN 'NULL' WHEN CarId = 0 THEN '0'
              WHEN CarId < 0 THEN '<0' ELSE '>0' END
UNION ALL
SELECT  'VinEngineMapping',
        CASE WHEN CarId IS NULL THEN 'NULL' WHEN CarId = 0 THEN '0'
             WHEN CarId < 0 THEN '<0' ELSE '>0' END,
        COUNT(*), COUNT(DISTINCT VIN)
FROM    TecDoc.VinEngineMapping
GROUP BY CASE WHEN CarId IS NULL THEN 'NULL' WHEN CarId = 0 THEN '0'
              WHEN CarId < 0 THEN '<0' ELSE '>0' END
ORDER BY SourceTable, CarIdBucket;

/* ---------------------------------------------------------------------
   Part 4. Seed preview: the same logic as proc 2, steps 1-2, counted only.
   COLLATE DATABASE_DEFAULT avoids a collation error here; if Part 1 shows
   different collations, proc 2 needs the same COLLATE.
   Compare with the design doc: ~3,110 variants, 797 with > 1 type,
   ~4,568 distinct vehicle types.
   --------------------------------------------------------------------- */
DROP TABLE IF EXISTS #Dec, #Seed;

SELECT  VIN, CarId, MIN(SrcRank) AS SrcRank
INTO    #Dec
FROM (
    SELECT UPPER(LTRIM(RTRIM(CAST(e.VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT AS VIN,
           CAST(e.CarId AS int) AS CarId, 1 AS SrcRank
    FROM   TecDoc.EngineVinMappings e
    WHERE  e.CarId > 0
    UNION ALL
    SELECT UPPER(LTRIM(RTRIM(CAST(m.VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT,
           CAST(m.CarId AS int), 2
    FROM   TecDoc.VinEngineMapping m
    WHERE  m.CarId > 0
) x
WHERE LEN(VIN) BETWEEN 11 AND 20
GROUP BY VIN, CarId;

SELECT  d.VIN, d.CarId, d.SrcRank,
        CAST(r.tozeret_cd AS int) AS tozeret_cd, CAST(r.degem_cd AS int) AS degem_cd,
        CAST(r.shnat_yitzur AS smallint) AS shnat_yitzur, CAST(r.sug_degem AS char(1)) AS sug_degem
INTO    #Seed
FROM    #Dec d
JOIN    TransportGOV.v_VehicleRegistration r
        ON UPPER(LTRIM(RTRIM(r.misgeret))) COLLATE DATABASE_DEFAULT = d.VIN
WHERE   r.sug_degem IN ('P','M');

SELECT  (SELECT COUNT(DISTINCT VIN) FROM #Dec)                         AS DecodedVins,
        (SELECT COUNT(*) FROM (SELECT VIN FROM #Dec GROUP BY VIN
                               HAVING COUNT(DISTINCT CarId) > 1) v)    AS VinsWithSeveralTypes,
        (SELECT COUNT(DISTINCT VIN) FROM #Seed)                        AS VinsMatchedToRegistration,
        (SELECT COUNT(*) FROM (SELECT DISTINCT tozeret_cd, degem_cd, shnat_yitzur, sug_degem
                               FROM #Seed) v)                          AS VariantsSeeded,
        (SELECT COUNT(*) FROM (SELECT tozeret_cd, degem_cd, shnat_yitzur, sug_degem FROM #Seed
                               GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem
                               HAVING COUNT(DISTINCT CarId) > 1) v)    AS VariantsWithSeveralTypes,
        (SELECT COUNT(DISTINCT CarId) FROM #Seed)                      AS DistinctVehicleTypes,
        (SELECT COUNT(*) FROM (SELECT DISTINCT tozeret_cd, degem_cd, shnat_yitzur, sug_degem, CarId
                               FROM #Seed) v)                          AS MapRowsExpected;

/* ---------------------------------------------------------------------
   Part 5. Disagreements the seed keeps silently.
   5a: VINs whose two tables name DIFFERENT vehicle types (both are kept as
       candidates; "new table wins" only decides the Source label).
   5b: decoded VINs registered on more than one row / variant.
   --------------------------------------------------------------------- */
WITH n AS (SELECT DISTINCT UPPER(LTRIM(RTRIM(CAST(VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT AS VIN,
                          CAST(CarId AS int) AS CarId
            FROM TecDoc.EngineVinMappings WHERE CarId > 0),
     o AS (SELECT DISTINCT UPPER(LTRIM(RTRIM(CAST(VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT AS VIN,
                          CAST(CarId AS int) AS CarId
            FROM TecDoc.VinEngineMapping WHERE CarId > 0),
     b AS (SELECT VIN FROM n INTERSECT SELECT VIN FROM o)
SELECT  COUNT(*)                                     AS VinsInBothTables,
        SUM(CASE WHEN x.Diff > 0 THEN 1 ELSE 0 END) AS VinsTablesDisagree
FROM    b
CROSS APPLY (SELECT COUNT(*) AS Diff
             FROM ( (SELECT CarId FROM n WHERE n.VIN = b.VIN
                     EXCEPT SELECT CarId FROM o WHERE o.VIN = b.VIN)
                    UNION ALL
                    (SELECT CarId FROM o WHERE o.VIN = b.VIN
                     EXCEPT SELECT CarId FROM n WHERE n.VIN = b.VIN) ) d) x;

SELECT  COUNT(*) AS VinsOnSeveralVariants
FROM (
    SELECT VIN FROM #Seed
    GROUP BY VIN
    HAVING COUNT(DISTINCT CONCAT(tozeret_cd,'/',degem_cd,'/',shnat_yitzur,'/',sug_degem)) > 1
) v;

/* ---------------------------------------------------------------------
   Part 6. Conflict flag preview (proc 1, rule 4) without writing.
   --------------------------------------------------------------------- */
;WITH Fam AS (
    SELECT  CAST(r.tozeret_cd AS int) AS tozeret_cd, CAST(r.degem_cd AS int) AS degem_cd,
            CAST(r.shnat_yitzur AS smallint) AS shnat_yitzur, CAST(r.sug_degem AS char(1)) AS sug_degem,
            f.EngineFamily, COUNT(*) AS Cars
    FROM    TransportGOV.v_VehicleRegistration r
    CROSS APPLY (SELECT NULLIF(LEFT(UPPER(
                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(LTRIM(RTRIM(r.degem_manoa)),
                    N' ',N''),N'-',N''),N'.',N''),N'/',N''),N'O',N'0')),3),N'') AS EngineFamily) f
    WHERE   r.sug_degem IN ('P','M')
    GROUP BY CAST(r.tozeret_cd AS int), CAST(r.degem_cd AS int),
             CAST(r.shnat_yitzur AS smallint), CAST(r.sug_degem AS char(1)), f.EngineFamily
), Var AS (
    SELECT  tozeret_cd, degem_cd, shnat_yitzur, sug_degem, SUM(Cars) AS TotalCars,
            SUM(CASE WHEN EngineFamily IS NOT NULL THEN Cars ELSE 0 END) AS CarsWithCode,
            MAX(CASE WHEN EngineFamily IS NOT NULL THEN Cars END)        AS MainFamilyCars
    FROM    Fam
    GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem
)
SELECT  COUNT(*)       AS Variants,
        SUM(TotalCars) AS Cars,
        SUM(CASE WHEN CarsWithCode >= 10 AND CarsWithCode - MainFamilyCars >= 2
                  AND MainFamilyCars < 0.95 * CarsWithCode THEN 1 ELSE 0 END)         AS ConflictVariants,
        SUM(CASE WHEN CarsWithCode >= 10 AND CarsWithCode - MainFamilyCars >= 2
                  AND MainFamilyCars < 0.95 * CarsWithCode THEN TotalCars ELSE 0 END) AS ConflictCars
FROM    Var;

DROP TABLE IF EXISTS #Dec, #Seed;
