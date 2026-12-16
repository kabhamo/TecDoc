# Vehicle-to-parts matching: problem and proposed redesign

Status: design approved, implementation in progress · Author: Mohammad Kabha · Data as of 2026-12-04, preview 2026-12-08 (BITESTSRV) · Updated 2026-12-11 with verified API and database findings · Updated 2026-12-16 with approved design changes (model key, matching rules, tables)

## Summary

BI links registered vehicles (Ministry of Transport data) to TecDoc spare parts through the government engine code, `degem_manoa`. That code is typed by hand, so it often contains typos and inconsistent spellings. When it's wrong, a vehicle gets no parts or the wrong parts. The fixes so far work around individual cases. This document proposes changing the matching key from the engine code to the vehicle's **model** (manufacturer + model code + year + vehicle class), resolved once per model to TecDoc vehicle types.

## The problem

### How matching works today

```
TransportGOV.VehicleRegistrationData (monthly, data.gov.il)
   │  degem_manoa (hand-typed engine code)
   ▼
TecDoc.GovToTecDocEngineMapping (view, per engine code)
   1. degem_manoa equals a TecDoc engine code in TecDoc.EngineArticles, or
   2. one VIN of a car with that code was decoded by TecDoc (fetch-engines-by-vin)
   ▼
TecDoc.EngineArticles (articles per TecDoc engine code, copied once per degem_manoa)
   ▼
BI dashboard
```

### What goes wrong

| Issue | Example | Effect |
|---|---|---|
| **Typos in the engine code** | BMW 430i xDrive (type `51HB`): 23 cars say `B48B20B`; 7 others carry 5 misspellings (`B48B30B`, `B58B20B`, `B4820B`, `B48B2001`). `B58B20B` is not a real engine. | The misspelled cars get no parts. About **45,000 vehicles** have no match at all. |
| **One VIN decode is copied to every car with the same code** | `EBZ ECL` (an electric Porsche Macan 4): TecDoc could only tell "a Macan" from its VIN, returned 23 vehicle types, and the job saved all their engines: **39 petrol/diesel codes**. | An electric car is linked to oil filters and spark plugs. Junk codes shared by unrelated cars (`121`, `9999`, `CAT`) spread one car's engines to all of them. |
| **An engine code does not identify a vehicle** | `B48B20B` is used in dozens of BMW and Mini models. | Parts that depend on the vehicle (brakes, filters, belts) can't be told apart by engine code alone. |
| **Rows copied per code** | `TecDoc.EngineArticles` repeats each article row once per government code. | **15.0M of its 26.4M rows** are copies; one wrong mapping adds tens of thousands of rows; the sync needs batching and several runs. |
| **Failures are not recorded** | The VIN job retries every unmatched engine on each run. | We pay TecDoc again for lookups that already failed. |

## Proposed design: match by model, not by engine code

The registration data already has a structured model key that is assigned by system, not typed per car:

**`tozeret_cd` + `degem_cd` + `shnat_yitzur` + `sug_degem`** (manufacturer, government model code, year, vehicle class `P` private / `M` commercial)

Validated: **35,681** model variants with zero duplicate keys, covering all 1,005,645 registered cars. Only **389 cars (220 variants)** have no row in `TransportGOV.VehicleModelCatalog`.

TecDoc links parts to **vehicle types** (`linkageTargetId`), not to engine codes. `TecDoc.EngineArticles` already stores that ID.

**Data sources**

| Source | Used for |
|---|---|
| `TransportGOV.v_VehicleRegistration` | Vehicles, VINs, government engine codes (`degem_manoa`) |
| `TransportGOV.VehicleModelCatalog` | Fuel, engine capacity and horsepower per model variant |
| `TecDoc.EngineVinMappings`, `TecDoc.VinEngineMapping` | VINs already decoded by TecDoc, used to seed the map without new calls |

```
Vehicle ──model key──▶ TecDoc.GovModelVehicleMap ──linkageTargetId──▶ parts
                       (resolved once per model)
```

1. **Resolve each model variant once.** Seed the map from VINs TecDoc already decoded first, then decode VINs only for variants still without a candidate: **1 VIN per normal variant, up to 3 for engine-conflict variants**, with `getVehiclesByVIN`. Store the TecDoc vehicle types in a mapping table (model key → `linkageTargetId`, sample VIN, source, check flags, selected, confidence, checked-at).
   - **Keep every candidate** TecDoc returns, with one flag per check: `P` pass, `E` pass with an exception, `F` fail, `N` not checked. Candidates that aren't selected stay in the table, so a rule can be changed and re-applied without new TecDoc calls.
   - **Checks** against the government data:
     - Fuel: from `VehicleModelCatalog` first, the registration when the catalog value is unknown. LPG counts as Petrol. Hybrid vs petrol is compatible but flagged `E`.
     - Year inside TecDoc's production period; engine capacity and power from `VehicleModelCatalog`. A missing capacity or power value gives `N` (not checked).
   - **Selection:** a candidate is selected automatically only when it is the **only eligible one** (no check failed). Several eligible candidates → variant `Ambiguous`; none → `Unresolved`. A manual override always takes priority.
   - **Engine codes** are only diagnostics: normalised (uppercase, spaces / `-` / `.` / `/` removed, `O` replaced by `0`); the engine family is the first 3 normalised characters. A variant is an **engine conflict** when it has at least 10 cars with an engine code, at least 2 of them outside the main family, and the main family is under 95%.
   - The TecDoc details the checks use (fuel, capacity, power, production period, engine codes) come from `getLinkageTargets` and are stored once per vehicle type.
   - Every billed VIN decode is logged, failures included, so it's never paid for twice.
2. **Fetch parts per vehicle type** (`linkageTargetId`). That's the call `fetch-articles-by-engine` already makes internally.
3. **BI joins** vehicle → model map → `linkageTargetId` → parts. The TecDoc engine code is an attribute of the vehicle type. `degem_manoa` stays for display and a data-quality report ("government engine code disagrees with TecDoc").
4. **Store relationships once.** No per-code copy rows: the many-to-many between models, vehicle types and parts lives in link tables and is joined when queried.
5. **One monthly SQL Agent chain:** government load → resolve **new** model variants only → fetch parts for **new** vehicle types only → refresh the BI tables.

For the 430i above: model `143 / 2739 / 2026` resolves to a 430i xDrive vehicle type with a B48B20B engine. The typo never takes part in the match.

## Preview on real vehicles

[`Database/Preview_VehicleMatchingByModel.sql`](../Database/Preview_VehicleMatchingByModel.sql) compares today's result with the new design for a list of VINs. It is read-only, makes no TecDoc calls, and runs in about 10 seconds; edit its `@Examples` list to try other cars. The "new" side uses only VINs TecDoc already decoded, so a model nobody decoded yet shows an estimate instead.

Results on 2026-12-08:

| # | Vehicle | Government code | Today | New design |
|---|---|---|---|---|
| 1 | BMW 430i xDrive 2026 | `B58B20B` (typo) | No TecDoc code, **0 parts** | Model not decoded yet (≈1 call). Estimate: `B48B20B`, which 78% of the model's cars map to |
| 2 | Porsche Macan 4 2026 (electric) | `EBZ ECL` | **39** petrol/diesel engine codes, 2,867 parts | **Ambiguous:** the VIN matched 23 vehicle types (incl. Cayenne Coupé and 911). Flagged; a fuel filter (electric) removes them all, so it's marked unresolved instead of showing wrong parts |
| 3 | VW Touareg 2011 | `CAT` (junk) | 14 engine codes, 1,251 parts | **Ambiguous:** 8 Touareg (7P5) types. At least it's the right car; narrowed by fuel and engine size, or flagged |
| 4 | Skoda Yeti 2012 | `CBZ` (cut short) | `CBZB`, 5,435 parts (correct only because one VIN with this code happened to be decoded) | Resolved from the model: Yeti (5L), `CBZB`, **1,923 parts** |
| 5 | Skoda Yeti 2012 | `CBZB` (correct) | `CBZB`, 5,435 parts | Same as #4: Yeti (5L), `CBZB`, **1,923 parts** |
| 6 | Renault Mégane IV 2021 | `K9K872` (correct) | `K9K872`, 2,691 parts | Mégane IV Grand Coupé, `K9K872`/`K9K873`, **546 parts** |

What the examples show:
- **Typos stop mattering** (#1, #4): the car is matched through its model, so `B58B20B` or `CBZ` no longer decide the result.
- **Uncertain matches become visible** (#2, #3): today they're silently shown as many engines; in the new design they're flagged, and can be narrowed with what the registration already knows.
- **Correct cars get more precise parts** (#5, #6): today a car gets every part of its engine, across all vehicles that use it (2,691 for the K9K872, which is also in Nissan and Dacia models). Matched by vehicle type, the Mégane gets the 546 parts listed for the Mégane IV.

### Example 1 in depth: why the BMW 430i fails, and why decoding its VIN today wouldn't be enough

**What "decoded" means.** A VIN is decoded when we send it to TecDoc (`getVehiclesByVIN`, one billed call) and TecDoc answers which vehicle it is: make, model, version and TecDoc vehicle type ID. Answers are stored in `TecDoc.EngineVinMappings` (and the older `TecDoc.VinEngineMapping`). The preview makes no calls; it only reuses stored answers.

**Why the preview shows "not decoded yet".** The car's model variant is `143 / 2739 / 2026` (BMW, government model code 2739, year 2026): 9 cars in Israel. None of those 9 VINs has ever been sent to TecDoc, so there is no confirmed answer, and "New: parts" is 0. The estimate comes from the other cars of the same model:

| Government code on the 9 cars | Cars | Maps today to |
|---|---|---|
| `B48B20B` | 4 | `B48B20B` |
| `B48B30B` | 3 | `B48B20B` |
| `B58B20B` (this VIN) | 1 | nothing |
| `B4820B` | 1 | nothing |

7 of 9 cars (78%) point to `B48B20B`: a strong guess from our own data, confirmed only once a VIN of the model is decoded.

**So is the problem just that the VIN was never decoded?** Partly. Decoding it would give the car a TecDoc code even today, but not reliably, because the current design decodes **per government engine code** and gives the answer to every car with that code. Six cars carry `B58B20B`, and they are not the same car:

| Cars with `B58B20B` | Real engine |
|---|---|
| 5 × BMW 430i xDrive (incl. this VIN) | B48B20B |
| 1 × BMW M440i xDrive | B58B30 |

`fetch-engines-by-vin` picks **one** of those VINs:
- If it picks a 430i, `B58B20B` becomes `B48B20B` for all 6: this car is fixed, the **M440i becomes wrong**.
- If it picks the M440i, `B58B20B` becomes `B58B30` for all 6: **five 430i become wrong**.

Either way at least one car is wrong, and which one is chance. The same mechanism linked the electric Macan to 39 combustion engines (example 2).

Two more limits that decoding alone doesn't remove:
1. **Every misspelling needs its own decode.** The same 430i model also appears as `B4820B` and `B48B2001`. Each spelling is a separate "engine code" today, with the same risk each time.
2. **The result is engine-wide.** Even when correct, `B48B20B` brings the parts of every BMW and Mini with that engine (about 30,000 rows), not the 430i's.

**What the new design does instead.** It decodes one VIN and stores the answer for the **model**, not the engine code:
1. The monthly job sees model `143 / 2739 / 2026` was never resolved and sends one of its 9 VINs to TecDoc (1–2 calls, once).
2. TecDoc answers with the vehicle type, e.g. BMW 4 Coupé (G22) 430i xDrive with engine B48B20B.
3. All 9 cars of that model get it, whatever engine code was typed. The M440i is a different model, so it gets its own answer.
4. Parts are fetched for that vehicle type, so the car gets the 430i's parts.

In short: the missing decode is why the car shows **nothing** today; the engine-code key is why decoding it would still give **unreliable** results. A small "decode these VINs and store the answer per model" job is the first building block of the new design and would turn this row of the preview into a confirmed result.

## Size and cost (real data)

| | |
|---|---|
| Model variants in `v_VehicleRegistration` | **35,681** on the 4-part key (zero duplicate keys), covering all 1,005,645 vehicles; 389 cars (220 variants) missing from `VehicleModelCatalog`. The rows below were counted on the earlier 3-part key (35,512 variants) |
| Variants with 10+ vehicles | **9,844**, covering 944,837 vehicles (**94%**) |
| Variants already VIN-decoded (free to reuse) | 3,110, from both `TecDoc.EngineVinMappings` and the older `TecDoc.VinEngineMapping` (2,403 from the new table alone); 797 of them have more than one TecDoc vehicle type |
| TecDoc vehicle types in those decodes | about 4,568 (2,369 in `EngineVinMappings`, 2,199 more only in `VinEngineMapping`); each needs its details from `getLinkageTargets` once |
| TecDoc vehicle types that already have parts | 7,035 |
| Variants with no usable VIN (all masked) | 1,064 |

- **One-time:** 1 VIN decode per variant (up to 3 for engine-conflict variants), only for variants the seed doesn't cover; roughly **15–25K calls** for 94% coverage.
- **Monthly:** only new model variants, expected to be a few hundred calls.
- **Details backfill:** `getLinkageTargets` accepts several vehicle types in one request, so the ~4,568 already-decoded types are fetched in batches. Whether it's billed separately from `getVehiclesByVIN` is still to be confirmed with TecAlliance.

## Limits

It won't be literally 100%, but failures become visible instead of silent:
- Some VINs can't be decoded: masked VINs, some new or Chinese brands, models TecDoc doesn't cover. They're flagged as unresolved; the important ones go to the override table.
- One VIN can match several TecDoc variants (trim, power). They're kept with a low-confidence flag when the registration data can't narrow them.
- Some candidates are identical on every check. The Kangoo VIN `VF1KWR8B3K0033376` returns the passenger Kangoo (`128473`, `V`) and the Kangoo Express van (`129824`, `L`): same diesel `K9K 647`, 1461 cc, 91 HP, from 2017-08. Only the vehicle class tells them apart (see the proposed tie-breaker under [Open decisions](#open-decisions)).

## What has to change: code, database, or both

Both, but most of the TecDoc API code already exists. The government loader needs one more dataset (the model catalog).

| Where | Change |
|---|---|
| **TecDoc repo (C# console app)** | New job `resolve-models-by-vin`: reads new model variants from the database, decodes one or a few VINs per variant with the existing `getVehiclesByVIN` / `getLinkageTargets` calls, stores **every** vehicle type TecDoc returns (today's job keeps one: for the Kangoo VIN TecDoc returned 2 types and `EngineVinMappings` kept only `128473`), checks candidates by fuel type, year, engine capacity and power, and writes the result **including failures**. A one-time batched `getLinkageTargets` backfill for the ~4,568 already-decoded vehicle types. New job (or a mode of `fetch-articles-by-engine`) that fetches parts per vehicle type (`linkageTargetId`) for types that have none yet; `getArticles` per linkage target is already implemented. README and offline tests. |
| **Database (EnterpriseDatalake)** | **Created** (`01_GovModel_tables.sql`): `TecDoc.GovModelVariant` (variant status and conflict flag), `TecDoc.GovModelVehicleMap` (candidates, check flags, selection), `TecDoc.GovModelVinDecode` (VIN decode history), `TecDoc.VehicleTypeDetails` (TecDoc specifications), `TecDoc.VehicleTypeEngines` (TecDoc engine codes; one type can have several, e.g. `K9K872`/`K9K873`), `TecDoc.GovModelOverride` (manual overrides), `TecDoc.FuelTypeMap` (fuel normalisation). Stored procedures the jobs read from and write to. A BI view: vehicle → model map → vehicle type → engine code and parts. Later: remove the copy rows and `IsGovCodeCopy` from `TecDoc.EngineArticles`, and retire `TecDoc.GovToTecDocEngineMapping` and `TecDoc.SyncEngineArticlesGovCodes`. |
| **SQL Server Agent** | One monthly chain: government load (including the model catalog) → `resolve-models-by-vin` (new variants only) → fetch parts (new vehicle types only) → refresh BI tables. |
| **BI dashboard** | Join the registration view to the new BI view on the vehicle instead of joining `GovToTecDocEngineMapping` on `degem_manoa`. |
| **DataGovTransporationAPI (government loader)** | **Done:** the model catalog is loaded into `TransportGOV.VehicleModelCatalog`. It's the only government source of engine capacity and power per model variant. |

## Implementation status (2026-12-16)

- Tables: created in EnterpriseDatalake (`01_GovModel_tables.sql`).
- Stored procedures prepared, execution not yet confirmed:
  - `TecDoc.usp_GovModelVariant_Refresh`: fills `GovModelVariant` with new variants and recalculates the engine-conflict flag.
  - `TecDoc.usp_GovModelVehicleMap_Seed`: reuses the VINs already decoded (both VIN tables) as candidates, with no TecDoc calls.
- Next: validate the populated tables → backfill `getLinkageTargets` details → implement candidate evaluation (checks and selection) → pilot VIN resolution.

## Migration plan

1. Keep the current pipeline running.
2. Load the government model catalog (done) and backfill TecDoc details for the already-decoded vehicle types.
3. **Pilot:** resolve the top ~500 model variants (about 1,000 calls) and compare with the current mapping for BMW and VW.
4. Build the BI view on the new map and let the BI developer compare both side by side.
5. Switch the dashboard.
6. Retire the per-code copy rows (about 15M rows) and `TecDoc.GovToTecDocEngineMapping`.

Short-term stopgap until then: `Database/VehicleTecDocEngineCodes.sql` (per-vehicle table with a same-model fallback), if BI needs specific cars fixed now.

## Open decisions

Tracked in ClickUp `#z8rp3frnpx` (due 2026-12-18).

| Decision | Status |
|---|---|
| Candidate filtering | **Decided, 2026-12-16** (replaces the 2026-12-10 hybrid rule). All candidates are stored with flags `P` / `E` / `F` / `N`. A candidate is eligible when no check failed; a missing value gives `N`. It is selected automatically only when it is the only eligible candidate; otherwise the variant is `Ambiguous` (several) or `Unresolved` (none). A manual override always wins. |
| Filter tolerances | **Decided, 2026-12-11.** Year: passes inside TecDoc's production period; within 1 year of an edge passes with an edge flag; a missing end date means still in production. Engine capacity: ±50 cc. Power: ±5% (government `koah_sus` vs TecDoc `horsePowerFrom`/`horsePowerTo`, both in HP). |
| When no candidate passes | **Decided, 2026-12-16:** keep all rows, select none, status `Unresolved`, so BI shows no parts (as in the Macan example). |
| Fuel and engine-code rules | **Decided, 2026-12-16.** Fuel: catalog first, registration if the catalog value is unknown; LPG = Petrol; hybrid vs petrol passes with `E`. Engine codes: normalised (uppercase, no spaces / `-` / `.` / `/`, `O` → `0`); family = first 3 characters, diagnostics only; engine conflict = main family under 95% with at least 10 cars with a code and 2 outside the main family. |
| VIN decodes per variant | **Decided, 2026-12-16:** seed from existing decodes first; then 1 VIN per normal variant, up to 3 for engine-conflict variants. |
| Vehicle-class tie-breaker | *Proposed:* government `sug_degem` `P` prefers TecDoc `V` (passenger car), `M` prefers `L` (light commercial). Only breaks ties; never removes the last candidate. |
| Seed source | **Decided, 2026-12-16:** seed from both VIN tables (3,110 variants on the 3-part key) before any paid TecDoc call. In the older table, `SourceVIN` and `AttemptNumber` are empty in all 19,545 rows, and the seed matches each VIN to its own registered car. |
| Minimum confidence BI shows by default | *Proposed:* High + Medium. |
| Who maintains the manual-override table | Open. *Suggestion:* one named owner on the BI team, weekly review of unresolved and ambiguous variants. |
| One-time TecDoc budget | Open: about 15–25K `getVehiclesByVIN` calls for the full resolve, plus the details backfill. *Suggestion:* approve the ~500-variant pilot first. Depends on whether `getLinkageTargets` is billed separately. |

## Appendix: verified data

Checked 2026-12-10/11 on BITESTSRV, data.gov.il and the TecDoc Pegasus 3.0 JSON endpoint.

**TecDoc production period.** `TecDoc.EngineArticles.beginYear` / `endYear` are always `YYYY-MM`. Of 11,452,463 original rows (`IsGovCodeCopy = 0`), 1,453,447 (12.7%) have an empty `endYear` (still in production). The period belongs to the vehicle type: none of the 7,044 `LinkageTargetId`s has more than one value. Of the 2,369 vehicle types in `EngineVinMappings`, 1,370 already have a period there; the rest come from `getLinkageTargets`, where `endYearMonth` is missing from the response when the type is still in production.

**Government fuel values** (`sug_delek_nm` in `TransportGOV.v_VehicleRegistration`, 1,005,645 vehicles, no NULLs):

| Value | Vehicles | Meaning |
|---|---|---|
| בנזין | 759,340 | Petrol |
| דיזל | 196,840 | Diesel |
| חשמל | 24,920 | Electric |
| חשמל/בנזין | 21,773 | Petrol hybrid |
| חשמל/דיזל | 1,126 | Diesel hybrid |
| גפמ" | 1,002 | LPG |
| גפ"מ | 644 | LPG (second spelling; normalise) |

TecDoc fuel values seen so far: `Diesel` (`fuelTypeKey` 2). The other values are mapped from the pilot; the government `delek_cd` and TecDoc `fuelTypeKey` are not assumed to match.

**Government model catalog** (resource `142afde2-6228-49f9-8a29-9b6c3a0cbe40`, 95 fields). Filters on `tozeret_cd`, `degem_cd` and `shnat_yitzur` work. Fields used: `tozeret_cd`, `degem_cd`, `shnat_yitzur` (key), `sug_degem`, `tozar`, `degem_nm`, `kinuy_mishari`, `ramat_gimur`, `nefah_manoa`, `koah_sus`, `delek_cd`, `delek_nm`, `technologiat_hanaa_cd`, `technologiat_hanaa_nm`, `hanaa_nm`, `merkav`, `automatic_ind`, `mishkal_kolel`. Whether the key is unique across the whole catalog is checked on the first load.

**TecDoc fields used** (`getLinkageTargets`): `linkageTargetId`, `subLinkageTargetType`, `mfrId`, `mfrName`, `vehicleModelSeriesId`, `vehicleModelSeriesName`, `description`, `beginYearMonth`, `endYearMonth`, `fuelTypeKey`, `fuelType`, `capacityCC`, `horsePowerFrom`, `horsePowerTo`, `kiloWattsFrom`, `kiloWattsTo`, `bodyStyle`, `driveType`, `engines[].id`, `engines[].code`. Several `linkageTargetIds` can be sent in one request.

**Example: Kangoo VIN `VF1KWR8B3K0033376`** (model 928 / 96 / 2019, 640 registered cars)

| Check | Government | `128473` Kangoo (`V`) | `129824` Kangoo Express (`L`) |
|---|---|---|---|
| Year | 2019 | 2017-08 to (open): pass | 2017-08 to (open): pass |
| Fuel | דיזל | Diesel: pass | Diesel: pass |
| Engine capacity | 1461 | 1461 cc: pass | 1461 cc: pass |
| Power | 91 HP | 91 HP / 67 kW: pass | 91 HP / 67 kW: pass |
| Vehicle class | `sug_degem` = `P` | `V` (passenger) | `L` (light commercial) |
