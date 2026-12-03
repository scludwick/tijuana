# To-do: incorporate newly downloaded / updated plans (2026-12-03)

Compared `core_data/download_manifest.csv` against `plan_pdfs/`, `plan_txts_raw/`,
`plan_txts_raw_pages/`, `plan_txts_clean/` and the stage 03-05 outputs.

## Findings

- Manifest: 290 rows = 259 already_downloaded, 5 failed, 26 no_url. Every Region_Year
  with a URL has at least one file in `plan_pdfs/`.
- `plan_pdfs/` holds 941 PDFs (plus 37 .doc, 21 .org, 6 .html and some extensionless
  entries, which 01 ignores). The text folders hold ~906 (raw) / ~903 (pages) / ~907 (clean).
- **38 PDFs have no text output yet** (added 2025-03 and 2026-08 through 2026-12-03):

| Region_Year | new PDFs | notes |
|---|---|---|
| Region_31_2014 | 20 | chapter-by-chapter files, added today |
| Region_16_2008 | 11 | budget, workplan, page-range appendices (2026-11-25) |
| Region_05_2014 | 2 | Coachella Valley appendices + chapters (2026-09-15) |
| Region_05_2018 | 2 | CVIRWM Vol 1 + Vol 2 appendices (2026-09-15) |
| Region_01_2013 | 1 | `..._ARB_IRWMP_Section_5.parquet` (odd name, see below) |
| Region_08_2007 | 1 | `GBA-IRWMP` (the non-twin from DUPLICATES.md pair 17) |
| Region_36_2017 | 1 | `TStan-IRWM-Plan-Appendix` |
| Region_06_2014 | 1 | `?mdocs-file=505` (2025-03; odd name) |

- **1 PDF was replaced after it was converted**: `Region_16_2008_1-49` (PDF 2026-11-25,
  text 2026-04-16). 01 and 02 skip existing outputs, so it will not refresh without CLOBBER.
- **Orphan text outputs (no source PDF)**: `Region_06_2014_cabyregion.org`,
  `Region_06_2021_cabyregion.org`, `Region_44_2014_Westside-San-Joaquin-2014-IWRP-Draft-July2014`
  (raw and clean), `Region_NA_2012_GLAC_OSHARP_Appendices_Final` (clean only).
- **Existing PDFs missing the pages parquet** (raw TSV exists): `Region_01_2013_..._Back_Cover`,
  `Region_16_2019_appendix`, `Region_38_2007_combined`.
- **Failed downloads** (5): Region_29_2014, Region_29_2010 (sawpa.gov), Region_32_2018,
  Region_32_2013 (ocgov Box links), Region_33_2014 (southernsierra appendices PDF).
  Region_32_2013/2018 are not in `plan_pdfs/` at all unless added manually; check.
- Stage 03 outputs exist for 102 Region_Years (`raw_extracted_networks`, 2026-07-16;
  04/05 outputs 2026-11-20). Stage 03 skips existing extracts unless CLOBBER.

## Steps

1. [ ] Resolve open data questions first (cheap, avoids a second rerun):
   - [ ] Region_01_2013 `Section_5.parquet`, Region_06_2014 `?mdocs-file=505`: confirm they are real
         PDFs and rename if not. Check whether `Region_08_2007_GBA-IRWMP` should be kept
         (DUPLICATES.md pair 17 still needs manual review).
   - [ ] Decide whether the 5 failed downloads are retried (re-run `00_scraping.R`) or filled manually
         into `plan_pdfs/` / `emailed_plans/`; update the manifest `comment`.
   - [ ] Confirm whether Region_31_2014 should be 20 separate chapter files, and that none duplicate
         an existing Region_31_2014 PDF.
   - [ ] Confirm the twin cleanup (`XX_remove_twin_pdfs.R`) has been run since 2026-12-03 changes;
         re-check for new twins among the 38.
2. [ ] **Step 01 `01_pdftotext.py`**: converts the 38 new PDFs and removes the orphan outputs
       (it deletes outputs whose PDF is gone). For `Region_16_2008_1-49` and the 3 missing
       pages parquets, delete their outputs in `plan_txts_raw/`, `plan_txts_raw_pages/`
       and `plan_txts_clean/` first (or run with CLOBBER=1, slower).
3. [ ] **Step 02 `02_cleaningtxt.py`**: cleans the new files. Needed for the updated file too,
       so its clean parquet must be deleted or CLOBBER used.
       Also delete `Region_NA_2012_GLAC_OSHARP_Appendices_Final` from `plan_txts_clean/` (01 does not clean this folder).
4. [ ] **Check counts**: PDFs == raw == pages == clean (except non-PDF skips); no orphans.
5. [ ] **Step 03**: needs to re-run for the affected Region_Years only:
       Region_01_2013, 05_2014, 05_2018, 06_2014, 08_2007, 16_2008, 31_2014, 36_2017
       (plus 44_2014 and 06_2021 if orphans were removed; plus 38_2007 / 16_2019 / 01_2013 for the page fixes).
       Delete their `parsed_files/` groups and `raw_extracted_networks/extract_<RY>.RDS`, then run
       (03 skips existing extracts; CLOBBER=1 would redo all 102).
       Add any newly obtained Region_Years (e.g. failed downloads) at the same time.
6. [ ] **Step 04**: re-run (also for the affected Region_Years only; same skip behavior).
       Re-check the disambiguation dictionaries for new entity names.
7. [ ] **Step 05**: rebuild igraphs for the affected Region_Years.
8. [ ] **Step 06 audit** (`06_audit_pipeline.R`): confirm retention and no `duplicate_stems`.
9. [ ] Steps 07, 07a, 07b, 08: rerun descriptives and TERGM data prep, since the node/edge sets changed.
10. [ ] Update `core_data/README.md` / `code/README.md` with the new counts.

## Suggested commands (from repo root)

```bash
./code/run_pipeline.sh 01 02            # after deleting stale outputs for Region_16_2008_1-49
# remove affected parsed_files/ + extract_<RY>.RDS (and disambiguated copies), then:
./code/run_pipeline.sh 03 04 05
```
