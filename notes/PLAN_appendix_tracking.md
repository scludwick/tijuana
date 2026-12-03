# Plan: tracking whether plans and networks include appendices

Written 2026-12-03. Status: proposal, nothing implemented yet.
(An earlier attempt to prefix `appendix_` in `00_scraping.R` was reverted; it is now option A below.)

## Findings: where appendices are toggled

Nowhere. Searched all of `code/` (steps 00-08, `utils.R`, audit scripts).

- **00 / 00b (download, import):** copy everything into `plan_pdfs/`. `doc_type` from `planlinks.csv` is not carried into the manifest, filenames, or any later step.
- **01-03 (text, parse, extract):** parsed text is grouped by Region_Year (`region_year_key()`), so a Region_Year's plan, appendix, and combined files are merged into one network. The only appendix-related logic is `normalize_doc_stem()` (dedup of URL-encoding twins like `Appendix%20A` vs `Appendix_A`).
- **02_cleaningtxt.py:** drops mostly-numeric pages (`NUMERIC_DENSITY_MAX`) as a proxy for data tables/appendices. No explicit appendix rule.
- **04-08:** never refer to appendices. `extract_Region_XX_YYYY` objects do not record which documents they were built from.

## Findings: what is on disk

- `planlinks.csv` `doc_type` is the only structured record: appendix 115, plan_no_appendix 101, combined 49, emailed 2, plus 2 mixed-label rows ("plan_no_appendix, appendix"; "combined, plan_no_appendix, appendix").
- `plan_pdfs/`: 315 files, 105 Region_Years. By filename: 61 Region_Years have no appendix-named file, 7 have only appendix-named files, 37 are mixed. Some names are ambiguous (`...Appendices_090213.pdf`, `...Volume-2-Appendices.pdf`). Some files do not start with `Region_NN_YYYY`.
- Region_Years that are emailed only have no URL row in `planlinks.csv`, so no `doc_type` there.
- `emailed_plans/`: 21 items (to be renamed `manual_plans/`). Status is only in the name (`_combined`, `_appendix`, `_plan_no_appendix`). Some are folders, one is a zip. 00b keeps top-level names as is; files inside folders get `Region_Year_<leaf>`, so the folder's tag is lost.
- `plan_txts_clean/`: 907 parquet files that inherit the PDF filename and nothing else.

## Options

| Option | How | Pros | Cons |
|---|---|---|---|
| A. Filename tag | `appendix_` after Region_Year (from `doc_type`) | Visible everywhere, survives copies | Renames existing files; interacts with twin/dedup logic; needs a rename map (cf. `filename_renames.csv`) |
| B. Central registry | `document_registry.csv`: filename, region_year, doc_role (plan_only / appendix / combined / unknown), source (scraped / manual), classification method | No renames; hand-correctable; every step can join on it | Needs maintenance and an `unknown` fallback |
| C. Separate networks | Step 03 builds `plan_only` and `full` networks from the registry; step 05 keeps both sets of igraphs | Answers the question directly; allows comparison | Doubles downstream outputs; combined files cannot be separated |
| D. Provenance on outputs | Store `doc_roles_included` on each extract and igraph | Cheap; always visible | Does not control what goes in |

Recommendation: B as source of truth, C for networks, D so every network states its inputs. A is optional, and if wanted should be generated from the registry.

## Action plan

1. **Vocabulary.** Settle `plan_only`, `appendix`, `combined` (inseparable), `unknown`. Decide handling of the 2 mixed-label rows and "chapters" rows that include appendix chapters.
2. **Rename `emailed_plans/` to `manual_plans/`.** Update `00b_import_emailed_plans.R`, `code/README.md`, `core_data/README.md`, the `emailed` values in `planlinks.csv`, and `emailed_import_manifest.csv` (not currently on disk; check first).
3. **Build the registry** (`00c_build_registry.R`). Assign `doc_role` in order: (a) `planlinks.csv` `doc_type` joined via `download_manifest.csv` filenames; (b) tag in manual-plans names, extended to files inside folders; (c) filename regex (`append|apx|attachment`), low confidence; (d) else `unknown`. Hand-review `unknown` and ambiguous rows.
4. **Extend 00 and 00b** to write `doc_role` into their manifests so new files register automatically.
5. **Thread through the pipeline.** Step 03 selects documents via the registry and records `doc_roles_included`. Step 06 audit checks for unregistered files and appendix-only Region_Years. Steps 04/05/07/08 carry the tag.
6. **Test on a subset** (`TESTING_N`): verify one Region_Year with plan + appendices, compare `plan_only` vs `full`, then run everything.

## Open questions

- Main analysis: plan-only, full, or both?
- Do `combined` files count as full, or are they excluded from plan-only?
- Filename tag (option A) as well, or registry only?
