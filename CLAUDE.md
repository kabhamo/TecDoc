# TecDoc: vehicle-to-parts matching redesign

## What this project is
- BI links Israeli registered vehicles (Ministry of Transport, data.gov.il) to TecDoc (TecAlliance) spare parts.
- Today the match key is the hand-typed government engine code `degem_manoa` -> typos, wrong and missing parts.
- Redesign (see `docs/vehicle-matching-redesign.md`): match by **model** (`tozeret_cd` + `degem_cd` + `shnat_yitzur` + `sug_degem`),
  resolved once per model variant to TecDoc vehicle types (`linkageTargetId`) by VIN decode, then parts per vehicle type.
- Open decisions are tracked in ClickUp task `#z8rp3frnpx` (due 2026-12-18).

## Source code access
- The company's C# repo (`Afifi-Group-Data/TecDoc`, .NET Framework 4.7.2 console app) is NOT available here.
  Only `Program.cs` and the project README are shared, in `reference/` (git-ignored, not committed).
- Never reconstruct or guess the rest of the company code. Code written here is proposed code for Mohammad to merge
  into the company repo himself; say which existing files/classes it assumes.

## Company app facts (from the README)
- Jobs selected by CLI name (`TecDoc.exe <job>`), registered in `Jobs/JobRegistry.cs`, implementing `IJob`;
  old-style csproj (files listed explicitly); MSTest offline tests in `TecDoc.Tests` (fixtures, fake HttpMessageHandler).
- Config: `appsettings.json` -> `appsettings.Local.json` (git-ignored) -> env vars `TECDOC_` with `__` nesting.
- Flow in every job: DB source list -> `TecDocService` -> `ArticleProcessor` -> `DataTransfer` (TVPs -> stored proc).
- Per-item errors: `catch (Exception ex) when (!TecDocExceptions.IsFatal(ex))`, throw at the end if any failed.
- Existing jobs: fetch-articles, fetch-articles-by-supplier, fetch-articles-by-engine, fetch-engines-by-vin,
  download-images-from-priority, backfill-engine-links.

## Cost and safety rules
- **Every TecDoc call is billed.** Never run a job or make a TecDoc call from here. Any run instructions must set
  `Jobs:MaxApiCalls` and a filter, and suggest `Jobs:DryRun=true` first.
- Never write or commit credentials, connection strings or the TecDoc password. Never commit `appsettings.Local.json`.
- No database access from this session. SQL is written as scripts for Mohammad to review and run
  (database: EnterpriseDatalake on BITESTSRV; schemas `TecDoc.*`, `TransportGOV.*`).

## Repository
- Personal repo `kabhamo/TecDoc` (private): design docs, SQL scripts, proposed code, outputs.
