USE [EnterpriseDatalake];
GO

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
   Status stays 'Pending' – the check procedure (⑤) sets the final status.
   Confidence stays NULL – ⑤ caps seeded rows at 'Medium'.
   ===================================================================== */
CREATE OR ALTER PROCEDURE TecDoc.usp_GovModelVehicleMap_Seed
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DROP TABLE IF EXISTS #Dec, #Seed;

    /* 1. Distinct VIN -> CarId (= LinkageTargetId) from both tables; new table wins */
    SELECT  VIN, CarId,
            MIN(SrcRank)   AS SrcRank,      -- 1 = EngineVinMappings, 2 = VinEngineMapping
            MIN(DecodedAt) AS DecodedAt
    INTO    #Dec
    FROM (
        SELECT UPPER(LTRIM(RTRIM(CAST(e.VIN AS nvarchar(50))))) AS VIN,
               CAST(e.CarId AS int) AS CarId, 1 AS SrcRank, e.InsertedAt AS DecodedAt
        FROM   TecDoc.EngineVinMappings e
        WHERE  e.CarId > 0
        UNION ALL
        SELECT UPPER(LTRIM(RTRIM(m.VIN))), m.CarId, 2, m.CreatedDate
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
            ON UPPER(LTRIM(RTRIM(r.misgeret))) = d.VIN
    JOIN    TecDoc.GovModelVariant g
            ON  g.tozeret_cd   = CAST(r.tozeret_cd   AS int)
            AND g.degem_cd     = CAST(r.degem_cd     AS int)
            AND g.shnat_yitzur = CAST(r.shnat_yitzur AS smallint)
            AND g.sug_degem    = CAST(r.sug_degem    AS char(1));

    DECLARE @MapRows int = 0, @LogRows int = 0, @VarRows int = 0;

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
            @VarRows                                                       AS VariantsSeeded,
            (SELECT COUNT(*) FROM TecDoc.GovModelVariant
             WHERE CandidateCount = 0 AND VinsTried = 0)                   AS VariantsStillToResolve;
END;
GO

/* Run order */
EXEC TecDoc.usp_GovModelVariant_Refresh;
EXEC TecDoc.usp_GovModelVehicleMap_Seed;