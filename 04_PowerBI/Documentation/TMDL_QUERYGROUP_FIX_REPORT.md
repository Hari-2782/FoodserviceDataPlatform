# TMDL QueryGroup Fix Report — `FoodserviceAnalytics.pbip`

## 1. Root Cause
- **Error:** `Cannot resolve all the paths while de-serializing Database.`
- **Exact failure (reproduced via `Microsoft.PowerBI.Tabular.dll` `TmdlSerializer.DeserializeDatabaseFromFolder`):**
  - `Property QueryGroup of object "expression pServer" refers to an object which cannot be found`
  - `Property QueryGroup of object "expression pDatabase" refers to an object which cannot be found`
- **Cause:** `definition/expressions.tmdl` assigned `queryGroup: Parameters` to both `pServer` and `pDatabase`, while `definition/model.tmdl` never declared the `queryGroup Parameters` object (`QueryGroups.Count = 0`). No table partition referenced any `queryGroup`.

## 2. Correction Applied (Minimal, Strictly Inside `04_PowerBI/`)
Added the missing `queryGroup Parameters` declaration in `04_PowerBI/Datasets/FoodserviceAnalytics.SemanticModel/definition/model.tmdl`:

```tmdl
queryGroup Parameters

	annotation PBI_QueryGroupOrder = 0
```

- Preserved `expressions.tmdl` (`pServer = "localhost\DEPROJECT_RE"`, `pDatabase = "DE_FOOD_DW_TEST"` — single M literal backslash confirmed valid).
- Preserved all `12` tables (`11` data + `_Measures`), `27` measures, `30` relationships, `5` report pages, `61` visuals, Windows Auth, and `Import` mode.

## 3. Validation Results
- **Official Microsoft TMDL Deserializer (`Microsoft.PowerBI.Tabular.dll` from Power BI Desktop `2.161.851.0`):** **`DESERIALIZE_OK`** — `Tables=12`, `Rels=30`, `Exprs=2`, `QGroups=1 (Parameters)`, `TotalMeasures=27`, `0` errors.
- **Reusable validator added:** [validate_pbip.ps1](validate_pbip.ps1) (parses `.pbip`, `report.json`, and TMDL via Microsoft's DLL; checks all `queryGroup` references, `Import` mode, `pServer`/`pDatabase`, and zero prod DB references).
- **Desktop GUI Verification Status:** **Parser-verified with Power BI Desktop's own `Microsoft.PowerBI.Tabular.dll`, NOT yet interactively opened/refreshed in Power BI Desktop GUI** (no desktop GUI automation tool available in this session).
- **Database Safety:** Unchanged — `DE_FOOD_DW_TEST` retains `BatchID = 978` (`10,859` fact rows); production DBs (`DE_FOOD_DW`, `DE_FOOD_CONTROL`) hold `0` fact/batch rows.
