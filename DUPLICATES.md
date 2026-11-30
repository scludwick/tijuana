# Duplicate PDF "twins" (%20 vs underscore): findings and open fixes

Written 2026-11-30. Reconstructed from the code, READMEs and files on disk; the original session in which the problem was first identified left no record.

## The problem

Some PDFs exist twice in `tijuanabox/core_data/plan_pdfs/`: once with the URL-encoded original name (`%20` for spaces, also `+`, `%28`/`%29`) and once with underscores.

- Example: `Region_17_2013_Appendix%20C%20Groundwater%20Recharge%20Feasbility%20Study.pdf` and `Region_17_2013_Appendix_C_Groundwater_Recharge_Feasbility_Study.pdf`.
- 37 twin groups (names equal after URL-decoding, lowercasing, and collapsing non-alphanumerics to `_`).
- Twins propagate to every derived folder: `plan_txts_raw/`, `plan_txts_raw_pages/`, `plan_txts_clean/`, `parsed_files/` (873 files, 34 with `%`).

## Where it enters the pipeline

| Stage | File | Role |
|---|---|---|
| 00 | `code/00_scraping.R:20` | `sanitize_filename()` replaces spaces with `_` after `URLdecode`. New downloads get underscores; older downloads and manual/emailed copies kept `%20`. Likely origin. |
| 01, 02 | `code/01_pdftotext.py`, `code/02_cleaningtxt.py` | One output per PDF; only fix legacy `Region_X__YYYY`. No decoding or dedup, so every twin is carried forward. |
| 03 | `code/03_textnet_parse_and_extract.R:143-155` | Dedup guard (via `normalize_doc_stem()` in `code/utils.R:296-306`) before row-binding by Region_Year. |
| 06 | `code/06_audit_pipeline.R:66-78` | `dup_check()` flags `duplicate_stems`. |
| 07, 07a | `code/07_network_descriptives.R:170-209`, `code/07a_practice_network_change.R` | Title-key and page/word-count dedup for descriptives. |

Docs that conflict with the data: `code/README.md` states "All filenames use underscores, no spaces" and that filenames are sanitized at download. Neither is true of the files on disk.

## The 37 groups (`plan_pdfs/`)

MD5 and size were computed on 2026-11-25. 36 groups are byte-identical; group 17 is not.

| Group(s) | Region_Year | Document(s) | Size per file | Identical? |
|---|---|---|---|---|
| 1 | 02_2007 | AVIRWMP Complete | 18.0 MB | Yes |
| 2 | 02_2013 | AVIRWMP Full Document | 51.9 MB | Yes |
| 3 | 02_2019 | 2019 Final AV IRWMP | 76.2 MB | Yes |
| 4-15 | 02_2019 | Appendices A-L | 0.4-38 MB | Yes |
| 16 | 07_2005 | Att3_IG1_IRWMPlan_1of3 (`+%281%29` vs `+(1)`) | 14.3 MB | Yes |
| **17** | **08_2007** | **GBA-IRWMP vs GBA_IRWMP** | **19.95 MB vs 23.18 MB** | **No: different files, review manually** |
| 18 | 15_2020 | KIRWMP Update FINAL 2020-0311 | 12.3 MB | Yes |
| 19-30 | 17_2013 | Appendices A-L | 0.06-61 MB | Yes |
| 31 | 17_2013 | MIRWMP Revised Final | 7.1 MB | Yes |
| 32 | 17_2018 | Merced IRWMP Final w Appendices | 6.3 MB | Yes |
| 33 | 24_2019 | Poso Creek IRWM Plan Update | 29.9 MB | Yes |
| 34 | 27_2006 | Bay Area IRWMP 2006 | 23.3 MB | Yes |
| 35-36 | 44_2019 | WSJ IRWMP 2019 Final; WSJ IRWMP Appendices | 19.7 MB; 11.9 MB | Yes |
| 37 | 45_2007 | FINAL_IRWMP Document 5-10-07 (`+` vs `_`) | 24.0 MB | Yes |

Counts: 36 byte-identical groups, 1 non-identical (group 17). Correction to the earlier chat summary, which said "35 of 37": groups 1-16 and 18-37 are 36 groups, and all match on size and MD5.

To regenerate the full list with MD5s, hash the files grouped by the normalized stem above.

## Downstream effect: Region_17_2013 edge doubling

`tijuanabox/core_data/raw_extracted_networks/extract_Region_17_2013.RDS` (written 2026-07-16 23:43) contains edges from both copies of every twin.

- 12,026 edges total: 6,013 from `%20` files, 6,013 from underscore files. Each of the 13 twin pairs gives identical edge counts from both copies (e.g., Appendix L 804 + 804; MIRWMP Revised Final 2,870 + 2,870).
- Total dyad weight is 2,586 with twins versus 1,293 with one copy of each document, so every dyad weight is exactly doubled.

| Source | Target | Weight in extract | Correct weight |
|---|---|---|---|
| RWMG | RAC | 32 | 16 |
| RAC | RAC | 26 | 13 |
| RWMG | MIRWMP | 26 | 13 |
| RAC | MIRWMP | 16 | 8 |

- Region_44_2019 (2 documents) and Region_02_2019 (13 documents) show the same pattern.
- Not yet checked: whether `disambiguated_extracts.RDS` (2026-11-20) and `igraph_objects/` still carry the doubling. Relative structure within a region is mostly preserved; absolute counts, tie counts and cross-region comparisons are distorted.
- The stage 03 guard did not take effect in these saved extracts. Either it was added after 2026-07-16 or stage 03 has not been rerun. The July 2026 run logs contain no "duplicate-stem file(s) dropped" message.

## Status: mitigated in code, not resolved at the source

Open fixes:

1. Rerun stage 03 for Region_17_2013 and confirm the guard drops the `%20` twins and halves the edge counts. Then rerun for the other affected regions and downstream stages (04, 05, 07).
2. Quarantine (move, do not delete) the 36 confirmed twins and their derived files in `plan_pdfs/`, `plan_txts_raw/`, `plan_txts_raw_pages/`, `plan_txts_clean/`, `parsed_files/`. Prefer keeping the underscore name.
3. Manually review group 17 (Region_08_2007 GBA): decide which version belongs in the corpus.
4. Decode and sanitize filenames in `01_pdftotext.py` and `02_cleaningtxt.py` so twins cannot arise from mixed-source inputs.
5. Handle `+` and `%28`/`%29` in `normalize_doc_stem()`-based checks (already covered by the normalization, but confirm in tests).
6. Update `code/README.md` ("no spaces" claim) once the files are cleaned.
7. Refresh or retire `tijuanabox/core_data/duplicate_pdfs.csv` (2026-04-15): it uses the old `Region_1__2018` names, none of which exist now, and covers a different duplicate type (slug-prefixed copies). `code/XX_find_duplicate_pdfs.py` also misses double-underscore names because of its `REGION_YEAR_RE`.

## Related but separate

- Region 26 key collision: fixed 2026-07-16 (see `output/irwm_corpus_review.md`).
- Slug-prefixed copies (e.g. `Region_01_2013_american-river-basin-irwmp-2013-update_ARB_IRWMP_*`): handled by the title-key dedup in stages 07/07a.
