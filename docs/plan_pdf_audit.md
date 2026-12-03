# Plan PDF audit

Audit and cleanup of `tijuanabox/core_data/plan_pdfs/` (the input corpus), carried out in
November-December 2026. This replaces `DUPLICATES.md`. Scripts and run order are in
`code/audit_plan_pdfs/README.md`; outputs are in `output/audit/plan_pdfs/`.

## Why

The corpus accumulated redundant and oddly named files from several sources (scraper
downloads, manual downloads, emailed plans). Problems found:

1. **Twins:** the same PDF under names that differ only by URL-encoding or punctuation
   (`%20`, `+`, `%28`/`%29`, `-`, `_`). Likely origin: `sanitize_filename()` in
   `00_scraping.R` underscores spaces for new downloads, while older and manual copies
   kept `%20`.
2. **Same-Region_Year duplicates under different names:** slug-prefixed copies,
   `?mdocs-file=NNN` copies, CMS cache-busting suffixes.
3. **Structural redundancy:** a Region_Year holding a complete plan plus its section
   files, or a complete plan with appendices plus separate appendices.
4. **Unsafe file names:** commas, `&`, `?`, parentheses, non-ASCII characters, very long names.

Why it matters: stage 03 row-binds all parsed files of a Region_Year, so any
redundant file adds the same edges again and inflates dyad weights.
Region_17_2013 showed exactly doubled weights (12,026 edges, 6,013 from each copy;
total dyad weight 2,586 versus 1,293 with one copy per document); Region_02_2019 and
Region_44_2019 showed the same pattern. Stage 03 now has a guard that drops
duplicate-stem files, but the saved July 2026 extracts predate it.

## Workflow

| Step | Script | Result |
|---|---|---|
| Inventory | `01_inventory.R` | Per-file role, redundancy candidates, Region_Year structure flags |
| Review | `review_flags.csv` | Hand decisions per Region_Year and flag |
| Quarantine duplicates | `02_quarantine_duplicates.R` | MD5-identical twins and renamed copies moved to `_quarantine_duplicates/` |
| Sanitize names | `03_sanitize_names.R` | 80 renames planned and applied |

## Twins

37 groups, found by normalized stem (URL-decode, drop extension, lowercase, collapse
non-alphanumerics). MD5 and size were compared on 2026-11-25: 36 groups are
byte-identical and 1 is not.

| Region_Year | Groups | Documents |
|---|---|---|
| 02_2007, 02_2013 | 1, 2 | AVIRWMP complete / full document |
| 02_2019 | 3-15 | 2019 Final AV IRWMP; Appendices A-L |
| 07_2005 | 16 | Att3_IG1_IRWMPlan_1of3 (`+%281%29` vs `+(1)`) |
| **08_2007** | **17** | **GBA-IRWMP vs GBA_IRWMP: different files (19.95 vs 23.18 MB), not byte-identical** |
| 15_2020 | 18 | KIRWMP Update FINAL |
| 17_2013 | 19-31 | Appendices A-L; MIRWMP Revised Final |
| 17_2018 | 32 | Merced IRWMP Final w Appendices |
| 24_2019 | 33 | Poso Creek IRWM Plan Update |
| 27_2006 | 34 | Bay Area IRWMP 2006 |
| 44_2019 | 35-36 | WSJ IRWMP 2019 Final; Appendices |
| 45_2007 | 37 | FINAL_IRWMP Document 5-10-07 (`+` vs `_`) |

Group numbers are row labels from the original table and unrelated to region numbers.

Handling:
- The 36 identical pairs were resolved by `03a_quarantine_twins.R` (since merged into `02_quarantine_duplicates.R`), which keeps the name
  without `%` or `+` and moves the other copy and its same-stem files in `plan_txts_raw`,
  `plan_txts_raw_pages`, `plan_txts_clean` and `parsed_files` to
  `core_data/_quarantine_twins/<folder>/`. 36 PDFs are in `_quarantine_twins/plan_pdfs/`.
  Moves are logged in `_quarantine_twins/quarantine_manifest.csv`.
- Group 17 (GBA) is a version choice, not a duplicate. The corpus keeps `GBA_IRWMP`
  (`Region_08_2007`). The earlier one-off script for it, `XX_quarantine_gba_irwmp.R`,
  no longer exists.

## Structure review

`01_inventory.R` raises four flags per Region_Year: `complete_plus_sections`,
`complete_all_plus_appendices`, `multiple_complete` and `largest_approx_rest`
(three or more files where the others together are at least 80% of the largest).
Reviewed decisions are in `review_flags.csv` (2026-12-03):

| Region_Year | Flag | Decision |
|---|---|---|
| 02_2019, 18_2014, 41_2014 | largest_approx_rest | Checked, fine |
| 11_2013 | complete_all_plus_appendices | Checked, fine |
| 37_2016 | complete_plus_sections | Checked, redundancies deleted |
| 26_2013 | complete_plus_sections, complete_all_plus_appendices | Redundancies deleted |
| 40_2013 | complete_plus_sections, complete_all_plus_appendices | Redundancies deleted |

Files deleted during this review are not recorded in a manifest. A previous Region 26
quarantine is in `core_data/_quarantine_R26_R36/`.

## Same-year duplicates under different names

`02_quarantine_duplicates.R` handles these (same Region_Year and byte size, confirmed by MD5,
keeping the name the scraper would produce); it was merged from `03b_quarantine_redundant.R`.
No manifest or `_quarantine_redundant/` folder exists, so it is not known whether the old
script was ever run; these duplicates may have been removed by hand. On 2026-12-03 a dry run
of the merged script on the current corpus found no remaining duplicates (0 twins, 0 renamed
copies).

## File name sanitizing

The rename plan (`03c_rename_plan.R`, now `03_sanitize_names.R`) listed 80 renames in `plan_pdfs/` (commas, `&`, `?mdocs-file=`,
`(1)` browser suffixes, non-ASCII, `+`, and long names). `03d_rename_apply.R` applied them
on 2026-12-03 after pre-flight checks. The old-to-new mappings are in
`output/audit/plan_pdfs/rename_plan.csv` and `rename_backup_<timestamp>.csv`; the backups
are git-ignored. `core_data/filename_renames.csv` logs the same renames for the derived
folders.

## Not covered

- Extracts, disambiguated extracts, igraph objects and combined `.RDS` files were not
  touched. Stage 03 onward must be rerun for affected Region_Years (see
  `notes/TODO_rerun_2026-12-03.md`).
- Stages 01-02 do not decode or sanitize names, so mixed-source inputs can recreate twins.
  Rerunning the audit after adding PDFs is the current safeguard.
- `core_data/duplicate_pdfs.csv` (2026-04-15) uses old `Region_1__2018` names and is stale.

## Related files

- `code/audit_plan_pdfs/legacy_find_duplicate_pdfs.py`: earlier MD5-only duplicate report.
- `output/audit/pipeline/pipeline_audit.csv`: per-Region_Year retention audit of pipeline
  outputs (`06_audit_pipeline.R`). Not part of this audit.
- `output/audit/plan_pdfs/mdocs_rename_proposal.csv`: earlier draft for `?mdocs-file=` names.
- Region 26 key collision: fixed 2026-07-16, see `output/irwm_corpus_review.md`.
