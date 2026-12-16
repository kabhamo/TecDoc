USE [EnterpriseDatalake];
GO

/* =====================================================================
   Vehicle matching by model – new tables
   Model key : tozeret_cd + degem_cd + shnat_yitzur + sug_degem
   Check flag values (all checks):
     P = pass | E = pass with flag (year edge / hybrid vs petrol)
     F = fail | N = not checked (missing value on either side)
   ===================================================================== */

/* 1. Model variant status – one row per variant (incl. failures) */
IF OBJECT_ID(N'TecDoc.GovModelVariant', N'U') IS NULL
CREATE TABLE TecDoc.GovModelVariant (
    tozeret_cd        int          NOT NULL,
    degem_cd          int          NOT NULL,
    shnat_yitzur      smallint     NOT NULL,
    sug_degem         char(1)      NOT NULL,
    Status            varchar(12)  NOT NULL CONSTRAINT DF_GovModelVariant_Status DEFAULT ('Pending'),
    CandidateCount    smallint     NOT NULL CONSTRAINT DF_GovModelVariant_CandCnt DEFAULT (0),
    SelectedCount     smallint     NOT NULL CONSTRAINT DF_GovModelVariant_SelCnt  DEFAULT (0),
    IsEngineConflict  bit          NOT NULL CONSTRAINT DF_GovModelVariant_Conflict DEFAULT (0), -- rule 4: >=10 cars, >=2 outside main family, main < 95%
    VinsTried         tinyint      NOT NULL CONSTRAINT DF_GovModelVariant_VinsTried DEFAULT (0),
    LastAttemptAt     datetime2(3) NULL,
    NextRetryAt       datetime2(3) NULL,  -- NULL = never retry automatically
    CreatedAt         datetime2(3) NOT NULL CONSTRAINT DF_GovModelVariant_CreatedAt DEFAULT (SYSDATETIME()),
    UpdatedAt         datetime2(3) NOT NULL CONSTRAINT DF_GovModelVariant_UpdatedAt DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_GovModelVariant PRIMARY KEY CLUSTERED (tozeret_cd, degem_cd, shnat_yitzur, sug_degem),
    CONSTRAINT CK_GovModelVariant_SugDegem CHECK (sug_degem IN ('P','M')),
    CONSTRAINT CK_GovModelVariant_Status   CHECK (Status IN ('Pending','Resolved','Ambiguous','Unresolved','Failed','NoVin'))
);
GO

/* 2. VIN decode log – every billed getVehiclesByVIN call, incl. failures */
IF OBJECT_ID(N'TecDoc.GovModelVinDecode', N'U') IS NULL
CREATE TABLE TecDoc.GovModelVinDecode (
    Id                int IDENTITY(1,1) NOT NULL,
    VIN               varchar(20)   NOT NULL,
    tozeret_cd        int           NOT NULL,
    degem_cd          int           NOT NULL,
    shnat_yitzur      smallint      NOT NULL,
    sug_degem         char(1)       NOT NULL,
    EngineFamilyGov   varchar(10)   NULL,  -- family the VIN was picked for (conflict variants)
    DecodedAt         datetime2(3)  NOT NULL CONSTRAINT DF_GovModelVinDecode_DecodedAt DEFAULT (SYSDATETIME()),
    ResultCount       smallint      NOT NULL CONSTRAINT DF_GovModelVinDecode_ResultCount DEFAULT (0),
    Status            varchar(10)   NOT NULL,
    ErrorMessage      nvarchar(500) NULL,
    CONSTRAINT PK_GovModelVinDecode PRIMARY KEY CLUSTERED (Id),
    CONSTRAINT CK_GovModelVinDecode_Status CHECK (Status IN ('OK','NoMatch','Error')),
    CONSTRAINT FK_GovModelVinDecode_Variant FOREIGN KEY (tozeret_cd, degem_cd, shnat_yitzur, sug_degem)
        REFERENCES TecDoc.GovModelVariant (tozeret_cd, degem_cd, shnat_yitzur, sug_degem)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_GovModelVinDecode_VIN' AND object_id = OBJECT_ID(N'TecDoc.GovModelVinDecode'))
    CREATE NONCLUSTERED INDEX IX_GovModelVinDecode_VIN ON TecDoc.GovModelVinDecode (VIN);
GO

/* 3. Model -> TecDoc vehicle type map – one row per candidate */
IF OBJECT_ID(N'TecDoc.GovModelVehicleMap', N'U') IS NULL
CREATE TABLE TecDoc.GovModelVehicleMap (
    tozeret_cd        int          NOT NULL,
    degem_cd          int          NOT NULL,
    shnat_yitzur      smallint     NOT NULL,
    sug_degem         char(1)      NOT NULL,
    LinkageTargetId   int          NOT NULL,
    SampleVIN         varchar(20)  NULL,
    Source            varchar(10)  NOT NULL,
    YearMatch         char(1)      NOT NULL CONSTRAINT DF_GovModelVehicleMap_Year  DEFAULT ('N'),
    FuelMatch         char(1)      NOT NULL CONSTRAINT DF_GovModelVehicleMap_Fuel  DEFAULT ('N'),
    CapacityMatch     char(1)      NOT NULL CONSTRAINT DF_GovModelVehicleMap_Cap   DEFAULT ('N'),
    PowerMatch        char(1)      NOT NULL CONSTRAINT DF_GovModelVehicleMap_Power DEFAULT ('N'),
    ClassMatch        char(1)      NOT NULL CONSTRAINT DF_GovModelVehicleMap_Class DEFAULT ('N'), -- tie-breaker only
    IsSelected        bit          NOT NULL CONSTRAINT DF_GovModelVehicleMap_IsSel DEFAULT (0),
    Confidence        varchar(6)   NULL,
    FirstSeenAt       datetime2(3) NOT NULL CONSTRAINT DF_GovModelVehicleMap_FirstSeen DEFAULT (SYSDATETIME()),
    CheckedAt         datetime2(3) NULL,
    CONSTRAINT PK_GovModelVehicleMap PRIMARY KEY CLUSTERED (tozeret_cd, degem_cd, shnat_yitzur, sug_degem, LinkageTargetId),
    CONSTRAINT CK_GovModelVehicleMap_Source CHECK (Source IN ('SeedNew','SeedOld','Resolve','Override')),
    CONSTRAINT CK_GovModelVehicleMap_Flags  CHECK (
            YearMatch     IN ('P','E','F','N')
        AND FuelMatch     IN ('P','E','F','N')
        AND CapacityMatch IN ('P','E','F','N')
        AND PowerMatch    IN ('P','E','F','N')
        AND ClassMatch    IN ('P','F','N')),
    CONSTRAINT CK_GovModelVehicleMap_Conf CHECK (Confidence IS NULL OR Confidence IN ('High','Medium','Low')),
    CONSTRAINT FK_GovModelVehicleMap_Variant FOREIGN KEY (tozeret_cd, degem_cd, shnat_yitzur, sug_degem)
        REFERENCES TecDoc.GovModelVariant (tozeret_cd, degem_cd, shnat_yitzur, sug_degem)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_GovModelVehicleMap_LinkageTarget' AND object_id = OBJECT_ID(N'TecDoc.GovModelVehicleMap'))
    CREATE NONCLUSTERED INDEX IX_GovModelVehicleMap_LinkageTarget
        ON TecDoc.GovModelVehicleMap (LinkageTargetId) INCLUDE (IsSelected, Confidence);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_GovModelVehicleMap_Selected' AND object_id = OBJECT_ID(N'TecDoc.GovModelVehicleMap'))
    CREATE NONCLUSTERED INDEX IX_GovModelVehicleMap_Selected
        ON TecDoc.GovModelVehicleMap (tozeret_cd, degem_cd, shnat_yitzur, sug_degem)
        INCLUDE (LinkageTargetId, Confidence) WHERE IsSelected = 1;   -- BI join path
GO

/* 4. Manual overrides – always win over automatic selection */
IF OBJECT_ID(N'TecDoc.GovModelOverride', N'U') IS NULL
CREATE TABLE TecDoc.GovModelOverride (
    tozeret_cd        int           NOT NULL,
    degem_cd          int           NOT NULL,
    shnat_yitzur      smallint      NOT NULL,
    sug_degem         char(1)       NOT NULL,
    LinkageTargetId   int           NOT NULL,
    OverrideAction    varchar(6)    NOT NULL,
    Reason            nvarchar(300) NULL,
    CreatedBy         nvarchar(100) NOT NULL CONSTRAINT DF_GovModelOverride_CreatedBy DEFAULT (SUSER_SNAME()),
    CreatedAt         datetime2(3)  NOT NULL CONSTRAINT DF_GovModelOverride_CreatedAt DEFAULT (SYSDATETIME()),
    IsActive          bit           NOT NULL CONSTRAINT DF_GovModelOverride_IsActive DEFAULT (1),
    CONSTRAINT PK_GovModelOverride PRIMARY KEY CLUSTERED (tozeret_cd, degem_cd, shnat_yitzur, sug_degem, LinkageTargetId),
    CONSTRAINT CK_GovModelOverride_Action CHECK (OverrideAction IN ('Select','Reject'))
);
GO

/* 5. TecDoc vehicle type details (getLinkageTargets) – one row per type */
IF OBJECT_ID(N'TecDoc.VehicleTypeDetails', N'U') IS NULL
CREATE TABLE TecDoc.VehicleTypeDetails (
    LinkageTargetId        int           NOT NULL,
    SubLinkageTargetType   char(1)       NULL,   -- V = passenger, L = light commercial ...
    MfrId                  int           NULL,
    MfrName                nvarchar(100) NULL,
    VehicleModelSeriesId   int           NULL,
    VehicleModelSeriesName nvarchar(200) NULL,
    Description            nvarchar(200) NULL,
    BeginYearMonth         char(7)       NULL,   -- YYYY-MM
    EndYearMonth           char(7)       NULL,   -- NULL = still in production
    FuelTypeKey            int           NULL,
    FuelType               nvarchar(100) NULL,
    CapacityCC             int           NULL,
    HorsePowerFrom         smallint      NULL,
    HorsePowerTo           smallint      NULL,
    KiloWattsFrom          smallint      NULL,
    KiloWattsTo            smallint      NULL,
    BodyStyle              nvarchar(100) NULL,
    DriveType              nvarchar(100) NULL,
    FetchedAt              datetime2(3)  NOT NULL CONSTRAINT DF_VehicleTypeDetails_FetchedAt DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_VehicleTypeDetails PRIMARY KEY CLUSTERED (LinkageTargetId)
);
GO

/* 6. TecDoc engine codes per vehicle type (one type can have several) */
IF OBJECT_ID(N'TecDoc.VehicleTypeEngines', N'U') IS NULL
CREATE TABLE TecDoc.VehicleTypeEngines (
    LinkageTargetId   int           NOT NULL,
    EngineId          int           NOT NULL,
    EngineCode        nvarchar(50)  NOT NULL,   -- original, for display
    -- rule 2: upper, remove space - . /, O -> 0 (comparison only; apply the same to gov side)
    EngineCodeNorm AS UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(EngineCode,N' ',N''),N'-',N''),N'.',N''),N'/',N''),N'O',N'0')) PERSISTED,
    -- rule 3: family = first 3 chars (diagnostics only)
    EngineFamily   AS LEFT(UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(EngineCode,N' ',N''),N'-',N''),N'.',N''),N'/',N''),N'O',N'0')),3) PERSISTED,
    CONSTRAINT PK_VehicleTypeEngines PRIMARY KEY CLUSTERED (LinkageTargetId, EngineId),
    CONSTRAINT FK_VehicleTypeEngines_Details FOREIGN KEY (LinkageTargetId)
        REFERENCES TecDoc.VehicleTypeDetails (LinkageTargetId)
);
GO

/* 7. Fuel mapping – gov and TecDoc values to one fuel group */
IF OBJECT_ID(N'TecDoc.FuelTypeMap', N'U') IS NULL
CREATE TABLE TecDoc.FuelTypeMap (
    SourceSystem  varchar(6)    NOT NULL,   -- GOV / TECDOC
    SourceValue   nvarchar(50)  NOT NULL,   -- gov: delek_nm / sug_delek_nm ; TecDoc: fuelTypeKey
    SourceText    nvarchar(100) NULL,
    FuelGroup     varchar(15)   NULL,       -- NULL = unknown -> fall back / not checked
    CONSTRAINT PK_FuelTypeMap PRIMARY KEY CLUSTERED (SourceSystem, SourceValue),
    CONSTRAINT CK_FuelTypeMap_System CHECK (SourceSystem IN ('GOV','TECDOC')),
    CONSTRAINT CK_FuelTypeMap_Group  CHECK (FuelGroup IS NULL OR FuelGroup IN ('Petrol','Diesel','Electric','HybridPetrol','HybridDiesel'))
);
GO

/* Seed known values (idempotent). LPG = Petrol (rule 1). TecDoc: only Diesel verified so far. */
INSERT INTO TecDoc.FuelTypeMap (SourceSystem, SourceValue, SourceText, FuelGroup)
SELECT v.SourceSystem, v.SourceValue, v.SourceText, v.FuelGroup
FROM (VALUES
    ('GOV',    N'בנזין',        N'Petrol',          'Petrol'),
    ('GOV',    N'דיזל',         N'Diesel',          'Diesel'),
    ('GOV',    N'חשמל',         N'Electric',        'Electric'),
    ('GOV',    N'חשמל/בנזין',   N'Petrol hybrid',   'HybridPetrol'),
    ('GOV',    N'חשמל/דיזל',    N'Diesel hybrid',   'HybridDiesel'),
    ('GOV',    N'גפמ"',         N'LPG',             'Petrol'),
    ('GOV',    N'גפ"מ',         N'LPG (spelling 2)','Petrol'),
    ('GOV',    N'לא ידוע קוד',  N'Unknown',         NULL),
    ('TECDOC', N'2',            N'Diesel',          'Diesel')
) v (SourceSystem, SourceValue, SourceText, FuelGroup)
WHERE NOT EXISTS (SELECT 1 FROM TecDoc.FuelTypeMap f
                  WHERE f.SourceSystem = v.SourceSystem AND f.SourceValue = v.SourceValue);
GO

/* Quick check */
SELECT t.name AS TableName, SUM(p.rows) AS TotalRows
FROM sys.tables t
JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0,1)
WHERE SCHEMA_NAME(t.schema_id) = N'TecDoc'
  AND t.name IN (N'GovModelVariant',N'GovModelVinDecode',N'GovModelVehicleMap',N'GovModelOverride',
                 N'VehicleTypeDetails',N'VehicleTypeEngines',N'FuelTypeMap')
GROUP BY t.name;