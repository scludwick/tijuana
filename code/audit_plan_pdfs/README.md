# audit_plan_pdfs/

Audit and cleanup of the input corpus in `tijuanabox/core_data/plan_pdfs/`. These
scripts are not pipeline stages: run them interactively from the repo root, after
new PDFs are added and before stage 01. Background, findings and decisions are in
`docs/plan_pdf_audit.md`.

## Workflow

| Step | File | What it does | Writes |
|------|------|--------------|--------|
| 1. Inventory | `01_inventory.R` | Report only. Classifies each file by name (complete plan, appendix, section) and flags Region_Years that look redundant, using names and byte sizes. | `output/audit/plan_pdfs/files.csv`, `pairs.csv`, `region_years.csv` |
| (review) | `review_flags.csv` | Hand-maintained input: one row per reviewed `region_year` + `flag`. A reviewed flag is reported as `reviewed_ok`, and goes `stale` if the Region_Year's file count changes. | (edited by hand) |
| 2. Duplicates | `02_quarantine_duplicates.R` | Within a Region_Year, finds MD5-identical PDFs that are twins (same normalized name: `%20`, `+`, `-`, `_`) or renamed copies (same size: slug prefixes, `?mdocs-file=NNN`, cache-busting suffixes). Moves the non-kept copy and its derived files aside. Non-identical groups are reported and skipped. | `core_data/_quarantine_duplicates/` + `quarantine_manifest.csv` |
| 3. Names | `03_sanitize_names.R` | Plans ASCII-safe names (`[A-Za-z0-9_.-]`, length < 120), runs pre-flight checks, and with `APPLY <- TRUE` renames the PDFs and their derived files. | `output/audit/plan_pdfs/rename_plan.csv`, `rename_backup_<timestamp>.csv`, `core_data/filename_renames.csv` |
| 4. Re-verify | `01_inventory.R` | Rerun to confirm flags and counts. | |

`_helpers.R` holds the shared paths and the list of derived folders (sourced, not run).
`legacy_find_duplicate_pdfs.py` is the earlier MD5-only duplicate report; it predates
these scripts, misses double-underscore names, and is kept for reference.

Steps 2 and 3 replace four earlier scripts (`03a_quarantine_twins`, `03b_quarantine_redundant`,
`03c_rename_plan`, `03d_rename_apply`), which were merged because the twin and
same-size-duplicate logic overlapped and the rename plan and apply were always run together.
Quarantine moves made by the old scripts are in `core_data/_quarantine_twins/`.

## Safety

- Both step 2 and step 3 are dry runs by default. Set the flag before `source()`:
  `DRY_RUN <- FALSE; source("code/audit_plan_pdfs/02_quarantine_duplicates.R")` and
  `APPLY <- TRUE; source("code/audit_plan_pdfs/03_sanitize_names.R")`.
- Quarantine moves files (never deletes) and appends to a manifest. To restore, move a
  file back under the same name.
- Renaming covers `plan_pdfs/` and the same-stem files in `plan_txts_raw`,
  `plan_txts_raw_pages`, `plan_txts_clean` and `parsed_files`. Every rename is logged.
- None of these scripts touch `raw_extracted_networks/`, `disambiguated_extracted_networks/`,
  `igraph_objects/` or the combined `.RDS` files. Rerun stage 03+ for affected Region_Years.
- Both scripts accept a `core_dir` variable set before `source()` (and 03 also `out_dir`),
  which is how to test them on a scratch copy.

## Recommended order after adding PDFs

1. `01_inventory.R`, review the flags, and update `review_flags.csv`.
2. `02_quarantine_duplicates.R` as a dry run, check the list, then apply.
3. `03_sanitize_names.R` as a dry run, inspect `rename_plan.csv`, then apply.
4. `01_inventory.R` again, then stages 01-05 (`./code/run_pipeline.sh`).
