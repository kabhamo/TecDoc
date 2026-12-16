USE [EnterpriseDatalake];
GO

/* =====================================================================
   02 v2  NOT RUN - for review
   Changes from v1 (02_GovModel_feed_procs.sql), all marked "v2 fix":
   1. Seed also logs VINs whose earlier decode FAILED (no CarId > 0 in either
      table) as 'NoMatch', so the resolve job never pays for them again.
   2. New read-only procedure usp_GovModelVariant_GetToResolve: the resolve job
      takes its work list from it. It picks only variants with no candidate yet
      (CandidateCount = 0), so seeded variants are never decoded again, whatever
      the run order of the check procedure (5), and never offers a VIN that is
      already in the decode log.
   3. COLLATE DATABASE_DEFAULT on every VIN comparison between the two VIN
      tables and the registration view (avoids "Cannot resolve the collation
      conflict").
   usp_GovModelVariant_Refresh is unchanged.
   ===================================================================== */

/* =====================================================================
   ① Refresh model variants from the registration view  (monthly)
   - Inserts new 4-part keys as 'Pending'
   - Recalculates IsEngineConflict (rule 4) for all variants
   Writes: TecDoc.GovModelVariant only
   ===================================================================== */
CREATE OR ALTER PROCEDURE TecDoc.usp_GovModelVariant_Refresh
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DROP TABLE IF EXISTS #Fam, #Var;

    /* Cars per variant per engine family (rules 2 + 3 applied to degem_manoa) */
    SELECT  CAST(r.tozeret_cd   AS int)      AS tozeret_cd,
            CAST(r.degem_cd     AS int)      AS degem_cd,
            CAST(r.shnat_yitzur AS smallint) AS shnat_yitzur,
            CAST(r.sug_degem    AS char(1))  AS sug_degem,
            f.EngineFamily,
            COUNT(*)                         AS Cars
    INTO    #Fam
    FROM    TransportGOV.v_VehicleRegistration r
    CROSS APPLY (SELECT NULLIF(LEFT(UPPER(
                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(LTRIM(RTRIM(r.degem_manoa)),
                    N' ',N''),N'-',N''),N'.',N''),N'/',N''),N'O',N'0')),3),N'') AS EngineFamily) f
    WHERE   r.sug_degem IN ('P','M')
    GROUP BY CAST(r.tozeret_cd AS int), CAST(r.degem_cd AS int),
             CAST(r.shnat_yitzur AS smallint), CAST(r.sug_degem AS char(1)), f.EngineFamily;

    /* Variant level + conflict flag:
       >= 10 cars with a code, >= 2 cars outside the main family, main family < 95% */
    SELECT  tozeret_cd, degem_cd, shnat_yitzur, sug_degem,
            SUM(Cars) AS TotalCars,
            CASE WHEN SUM(CASE WHEN EngineFamily IS NOT NULL THEN Cars ELSE 0 END) >= 10
                  AND SUM(CASE WHEN EngineFamily IS NOT NULL THEN Cars ELSE 0 END)
                      - MAX(CASE WHEN EngineFamily IS NOT NULL THEN Cars END) >= 2
                  AND MAX(CASE WHEN EngineFamily IS NOT NULL THEN Cars END)
                      < 0.95 * SUM(CASE WHEN EngineFamily IS NOT NULL THEN Cars ELSE 0 END)
                 THEN 1 ELSE 0 END AS IsEngineConflict
    INTO    #Var
    FROM    #Fam
    GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem;

    DECLARE @Inserted int = 0, @Updated int = 0;

    BEGIN TRAN;

        INSERT INTO TecDoc.GovModelVariant (tozeret_cd, degem_cd, shnat_yitzur, sug_degem, IsEngineConflict)
        SELECT v.tozeret_cd, v.degem_cd, v.shnat_yitzur, v.sug_degem, v.IsEngineConflict
        FROM   #Var v
        WHERE  NOT EXISTS (SELECT 1 FROM TecDoc.GovModelVariant g
                           WHERE g.tozeret_cd = v.tozeret_cd AND g.degem_cd = v.degem_cd
                             AND g.shnat_yitzur = v.shnat_yitzur AND g.sug_degem = v.sug_degem);
        SET @Inserted = @@ROWCOUNT;

        UPDATE g
        SET    g.IsEngineConflict = v.IsEngineConflict,
               g.UpdatedAt        = SYSDATETIME()
        FROM   TecDoc.GovModelVariant g
        JOIN   #Var v
               ON  v.tozeret_cd = g.tozeret_cd AND v.degem_cd = g.degem_cd
               AND v.shnat_yitzur = g.shnat_yitzur AND v.sug_degem = g.sug_degem
        WHERE  g.IsEngineConflict <> v.IsEngineConflict;
        SET @Updated = @@ROWCOUNT;

    COMMIT;

    SELECT  @Inserted                                 AS VariantsInserted,
            @Updated                                  AS ConflictFlagsChanged,
            (SELECT COUNT(*) FROM #Var)               AS VariantsInRegistration,
            (SELECT SUM(IsEngineConflict) FROM #Var)  AS ConflictVariants,
            (SELECT SUM(TotalCars) FROM #Var)         AS TotalCars;
END;
GO

/* =====================================================================
   ② Seed the map from VINs already decoded  (one-time, no TecDoc calls)
   Sources: TecDoc.EngineVinMappings (SeedNew), TecDoc.VinEngineMapping (SeedOld)
   Writes : GovModelVehicleMap, GovModelVinDecode, GovModelVariant (counts)
   v2 fix 1: earlier failed decodes are logged too ('NoMatch', ResultCount 0).
   Status stays 'Pending' – the check procedure (⑤) sets the final status.
   Confidence stays NULL – ⑤ caps seeded rows at 'Medium'.
   ===================================================================== */
CREATE OR ALTER PROCEDURE TecDoc.usp_GovModelVehicleMap_Seed
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DROP TABLE IF EXISTS #Dec, #Seed, #Fail;

    /* 1. Distinct VIN -> CarId (= LinkageTargetId) from both tables; new table wins */
    SELECT  VIN, CarId,
            MIN(SrcRank)   AS SrcRank,      -- 1 = EngineVinMappings, 2 = VinEngineMapping
            MIN(DecodedAt) AS DecodedAt
    INTO    #Dec
    FROM (
        SELECT UPPER(LTRIM(RTRIM(CAST(e.VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT AS VIN,  -- v2 fix 3
               CAST(e.CarId AS int) AS CarId, 1 AS SrcRank, e.InsertedAt AS DecodedAt
        FROM   TecDoc.EngineVinMappings e
        WHERE  e.CarId > 0
        UNION ALL
        SELECT UPPER(LTRIM(RTRIM(m.VIN))) COLLATE DATABASE_DEFAULT, m.CarId, 2, m.CreatedDate  -- v2 fix 3
        FROM   TecDoc.VinEngineMapping m
        WHERE  m.CarId > 0
    ) x
    WHERE LEN(VIN) BETWEEN 11 AND 20
    GROUP BY VIN, CarId;

    /* 2. Attach each decoded VIN to its registered car's model variant */
    SELECT  d.VIN, d.CarId, d.SrcRank, d.DecodedAt,
            g.tozeret_cd, g.degem_cd, g.shnat_yitzur, g.sug_degem
    INTO    #Seed
    FROM    #Dec d
    JOIN    TransportGOV.v_VehicleRegistration r
            ON UPPER(LTRIM(RTRIM(r.misgeret))) COLLATE DATABASE_DEFAULT = d.VIN  -- v2 fix 3
    JOIN    TecDoc.GovModelVariant g
            ON  g.tozeret_cd   = CAST(r.tozeret_cd   AS int)
            AND g.degem_cd     = CAST(r.degem_cd     AS int)
            AND g.shnat_yitzur = CAST(r.shnat_yitzur AS smallint)
            AND g.sug_degem    = CAST(r.sug_degem    AS char(1));

    /* 2b. v2 fix 1: VINs decoded before WITHOUT a result (no CarId > 0 for the
           VIN in either table), attached to their registered car's variant */
    SELECT  f.VIN, MIN(f.DecodedAt) AS DecodedAt,
            g.tozeret_cd, g.degem_cd, g.shnat_yitzur, g.sug_degem
    INTO    #Fail
    FROM (
        SELECT UPPER(LTRIM(RTRIM(CAST(e.VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT AS VIN,
               e.InsertedAt AS DecodedAt
        FROM   TecDoc.EngineVinMappings e
        WHERE  e.CarId IS NULL OR e.CarId <= 0
        UNION ALL
        SELECT UPPER(LTRIM(RTRIM(CAST(m.VIN AS nvarchar(50))))) COLLATE DATABASE_DEFAULT,
               m.CreatedDate
        FROM   TecDoc.VinEngineMapping m
        WHERE  m.CarId IS NULL OR m.CarId <= 0
    ) f
    JOIN    TransportGOV.v_VehicleRegistration r
            ON UPPER(LTRIM(RTRIM(r.misgeret))) COLLATE DATABASE_DEFAULT = f.VIN
    JOIN    TecDoc.GovModelVariant g
            ON  g.tozeret_cd   = CAST(r.tozeret_cd   AS int)
            AND g.degem_cd     = CAST(r.degem_cd     AS int)
            AND g.shnat_yitzur = CAST(r.shnat_yitzur AS smallint)
            AND g.sug_degem    = CAST(r.sug_degem    AS char(1))
    WHERE   LEN(f.VIN) BETWEEN 11 AND 20
      AND   NOT EXISTS (SELECT 1 FROM #Dec d WHERE d.VIN = f.VIN)   -- a later success wins
    GROUP BY f.VIN, g.tozeret_cd, g.degem_cd, g.shnat_yitzur, g.sug_degem;

    DECLARE @MapRows int = 0, @LogRows int = 0, @FailRows int = 0, @VarRows int = 0;

    BEGIN TRAN;

        /* 3a. One candidate row per (variant, LinkageTargetId) */
        INSERT INTO TecDoc.GovModelVehicleMap
               (tozeret_cd, degem_cd, shnat_yitzur, sug_degem, LinkageTargetId, SampleVIN, Source)
        SELECT  s.tozeret_cd, s.degem_cd, s.shnat_yitzur, s.sug_degem, s.CarId,
                CAST(MIN(s.VIN) AS varchar(20)),
                CASE MIN(s.SrcRank) WHEN 1 THEN 'SeedNew' ELSE 'SeedOld' END
        FROM    #Seed s
        WHERE   NOT EXISTS (SELECT 1 FROM TecDoc.GovModelVehicleMap m
                            WHERE m.tozeret_cd = s.tozeret_cd AND m.degem_cd = s.degem_cd
                              AND m.shnat_yitzur = s.shnat_yitzur AND m.sug_degem = s.sug_degem
                              AND m.LinkageTargetId = s.CarId)
        GROUP BY s.tozeret_cd, s.degem_cd, s.shnat_yitzur, s.sug_degem, s.CarId;
        SET @MapRows = @@ROWCOUNT;

        /* 3b. Log each seeded VIN as an earlier decode, so it is never paid for again */
        INSERT INTO TecDoc.GovModelVinDecode
               (VIN, tozeret_cd, degem_cd, shnat_yitzur, sug_degem, DecodedAt, ResultCount, Status)
        SELECT  CAST(s.VIN AS varchar(20)), s.tozeret_cd, s.degem_cd, s.shnat_yitzur, s.sug_degem,
                COALESCE(MIN(s.DecodedAt), SYSDATETIME()),
                COUNT(DISTINCT s.CarId), 'OK'
        FROM    #Seed s
        WHERE   NOT EXISTS (SELECT 1 FROM TecDoc.GovModelVinDecode l
                            WHERE l.VIN = CAST(s.VIN AS varchar(20)))
        GROUP BY s.VIN, s.tozeret_cd, s.degem_cd, s.shnat_yitzur, s.sug_degem;
        SET @LogRows = @@ROWCOUNT;

        /* 3b-2. v2 fix 1: log earlier failed decodes, so they are never paid for again */
        INSERT INTO TecDoc.GovModelVinDecode
               (VIN, tozeret_cd, degem_cd, shnat_yitzur, sug_degem, DecodedAt, ResultCount, Status, ErrorMessage)
        SELECT  CAST(f.VIN AS varchar(20)), f.tozeret_cd, f.degem_cd, f.shnat_yitzur, f.sug_degem,
                COALESCE(f.DecodedAt, SYSDATETIME()), 0, 'NoMatch',
                N'Seeded: earlier decode returned no vehicle type'
        FROM    #Fail f
        WHERE   NOT EXISTS (SELECT 1 FROM TecDoc.GovModelVinDecode l
                            WHERE l.VIN = CAST(f.VIN AS varchar(20)));
        SET @FailRows = @@ROWCOUNT;

        /* 3c. Variant counts (status unchanged) */
        UPDATE  g
        SET     g.CandidateCount = c.Candidates,
                g.VinsTried      = CASE WHEN c.Vins > 255 THEN 255 ELSE c.Vins END,
                g.LastAttemptAt  = c.LastDecode,
                g.UpdatedAt      = SYSDATETIME()
        FROM    TecDoc.GovModelVariant g
        JOIN (
            SELECT  l.tozeret_cd, l.degem_cd, l.shnat_yitzur, l.sug_degem,
                    COUNT(*) AS Vins, MAX(l.DecodedAt) AS LastDecode,
                    (SELECT COUNT(*) FROM TecDoc.GovModelVehicleMap m
                     WHERE m.tozeret_cd = l.tozeret_cd AND m.degem_cd = l.degem_cd
                       AND m.shnat_yitzur = l.shnat_yitzur AND m.sug_degem = l.sug_degem) AS Candidates
            FROM    TecDoc.GovModelVinDecode l
            GROUP BY l.tozeret_cd, l.degem_cd, l.shnat_yitzur, l.sug_degem
        ) c
            ON  c.tozeret_cd = g.tozeret_cd AND c.degem_cd = g.degem_cd
            AND c.shnat_yitzur = g.shnat_yitzur AND c.sug_degem = g.sug_degem;
        SET @VarRows = @@ROWCOUNT;

    COMMIT;

    SELECT  (SELECT COUNT(DISTINCT VIN) FROM #Dec)                         AS DecodedVins,
            (SELECT COUNT(DISTINCT VIN) FROM #Seed)                        AS VinsMatchedToRegistration,
            (SELECT COUNT(DISTINCT VIN) FROM #Dec)
              - (SELECT COUNT(DISTINCT VIN) FROM #Seed)                    AS VinsNotInRegistration,
            @MapRows                                                       AS MapRowsInserted,
            @LogRows                                                       AS DecodeLogRowsInserted,
            @FailRows                                                      AS FailedVinsLogged,  -- v2 fix 1
            @VarRows                                                       AS VariantsSeeded,
            (SELECT COUNT(*) FROM TecDoc.GovModelVariant
             WHERE CandidateCount = 0 AND VinsTried = 0)                   AS VariantsStillToResolve;
END;
GO

/* =====================================================================
   ③ Work list for the resolve job  (read only)                v2 fix 2
   The resolve-models-by-vin job must take its variants and VINs from here.
   - Only Status 'Pending' variants with NO candidate yet (CandidateCount = 0):
     seeded variants are skipped even if the check procedure (5) has not run.
   - Variants whose earlier VINs all failed are offered again, with VINs not
     yet in GovModelVinDecode, until VinsTried reaches @MaxVinsPerVariant.
   - VINs: 17 characters, letters and digits only (masked VINs are skipped).
   - Largest variants (most registered cars) first.
   Reads: GovModelVariant, GovModelVinDecode, v_VehicleRegistration. Writes nothing.
   ===================================================================== */
CREATE OR ALTER PROCEDURE TecDoc.usp_GovModelVariant_GetToResolve
    @MaxVariants       int     = 500,   -- variants returned per call
    @VinsPerVariant    tinyint = 1,     -- VINs offered per variant per call
    @MaxVinsPerVariant tinyint = 3      -- total billed decodes allowed per variant
AS
BEGIN
    SET NOCOUNT ON;

    DROP TABLE IF EXISTS #Cand;

    /* Registered cars of the variants that still need a decode */
    SELECT  g.tozeret_cd, g.degem_cd, g.shnat_yitzur, g.sug_degem,
            g.VinsTried, g.IsEngineConflict,
            UPPER(LTRIM(RTRIM(r.misgeret))) COLLATE DATABASE_DEFAULT AS VIN
    INTO    #Cand
    FROM    TecDoc.GovModelVariant g
    JOIN    TransportGOV.v_VehicleRegistration r
            ON  CAST(r.tozeret_cd   AS int)      = g.tozeret_cd
            AND CAST(r.degem_cd     AS int)      = g.degem_cd
            AND CAST(r.shnat_yitzur AS smallint) = g.shnat_yitzur
            AND CAST(r.sug_degem    AS char(1))  = g.sug_degem
    WHERE   g.Status = 'Pending'
      AND   g.CandidateCount = 0
      AND   g.VinsTried < @MaxVinsPerVariant;

    ;WITH Variants AS (
        SELECT  TOP (@MaxVariants)
                tozeret_cd, degem_cd, shnat_yitzur, sug_degem, VinsTried, IsEngineConflict,
                COUNT(*) AS Cars
        FROM    #Cand
        GROUP BY tozeret_cd, degem_cd, shnat_yitzur, sug_degem, VinsTried, IsEngineConflict
        ORDER BY COUNT(*) DESC, tozeret_cd, degem_cd, shnat_yitzur, sug_degem
    ),
    Vins AS (
        SELECT  DISTINCT c.tozeret_cd, c.degem_cd, c.shnat_yitzur, c.sug_degem, c.VIN
        FROM    #Cand c
        WHERE   LEN(c.VIN) = 17
          AND   c.VIN NOT LIKE '%[^0-9A-Z]%'
          AND   NOT EXISTS (SELECT 1 FROM TecDoc.GovModelVinDecode l
                            WHERE l.VIN = CAST(c.VIN AS varchar(20)))
    ),
    Ranked AS (
        SELECT  v.tozeret_cd, v.degem_cd, v.shnat_yitzur, v.sug_degem,
                v.Cars, v.VinsTried, v.IsEngineConflict, x.VIN,
                ROW_NUMBER() OVER (PARTITION BY v.tozeret_cd, v.degem_cd, v.shnat_yitzur, v.sug_degem
                                   ORDER BY x.VIN) AS VinRank
        FROM    Variants v
        JOIN    Vins x
                ON  x.tozeret_cd = v.tozeret_cd AND x.degem_cd = v.degem_cd
                AND x.shnat_yitzur = v.shnat_yitzur AND x.sug_degem = v.sug_degem
    )
    SELECT  tozeret_cd, degem_cd, shnat_yitzur, sug_degem, Cars, VinsTried, IsEngineConflict,
            VIN, VinRank
    FROM    Ranked
    WHERE   VinRank <= @VinsPerVariant
      AND   VinRank <= @MaxVinsPerVariant - VinsTried
    ORDER BY Cars DESC, tozeret_cd, degem_cd, shnat_yitzur, sug_degem, VinRank;
    /* Variants that are not returned because they have no usable VIN left are
       the 'NoVin' cases: the check / status step marks them, this procedure only reads. */
END;
GO

/* Run order */
EXEC TecDoc.usp_GovModelVariant_Refresh;
EXEC TecDoc.usp_GovModelVehicleMap_Seed;
/* Not part of this run: the resolve job calls TecDoc.usp_GovModelVariant_GetToResolve. */