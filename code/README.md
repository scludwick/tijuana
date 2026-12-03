# Pipeline Overview

Extracts named-entity governance networks from California Integrated Regional
Water Management (IRWM) plan PDFs using spaCy (via textNet). The pipeline runs
stage by stage. All pipeline data — source PDFs, intermediate artifacts, and
outputs — lives under `tijuanabox/core_data/` (Box Drive, symlinked from the repo
root), mirroring the kings `data/core_data` layout (the older `raw_data/` +
`int_data/` split has been consolidated into this single `core_data/`). For a
map of those data folders see `tijuanabox/core_data/README.md`; for data
provenance and acquisition notes see `tijuanabox/README.txt`. This README covers
the code/pipeline only.

The unit of analysis is **Region_Year** (e.g., `Region_07_2020`). Individual PDFs
are processed independently through PDF extraction and cleaning, then grouped by
Region_Year for parsing, network extraction, disambiguation, and graph building.

All pipeline scripts live directly in `code/` (flat layout) and carry a two-digit
prefix giving their run order. Run them from the repo root, e.g.
`Rscript code/03_textnet_parse_and_extract.R` or `python3 code/01_pdftotext.py`.
Side utilities that aren't part of the sequential workflow use an `XX_` prefix.
Dictionaries and their build scripts live in `code/dicts/`. Shared R config and
helpers live in `code/_config.R` (flags/tunables) and `code/utils.R` (dictionary
loaders, etc.) — both sourced, not run, so they carry no number.

---

## Stages

| Script | Language | Description |
|--------|----------|-------------|
| `00_scraping.R` | R | Downloads IRWM plan PDFs from URLs in `planlinks.csv` into `tijuanabox/core_data/plan_pdfs/` with Region_Year filename prefixes. New downloads are sanitized (URL-decoded, spaces → underscores) at download time; older downloads and manually added PDFs may carry URL-encoded names (`%20`, `+`, `%28`/`%29`) — see "Duplicate PDFs (twins)" below. |
| `01_pdftotext.py` | Python | Converts PDFs in `plan_pdfs/` to two artifacts: a TSV (`page\ttext`) in `plan_txts_raw/`, and a **newline-preserved per-page parquet** (`page`, `raw_text`) in `plan_txts_raw_pages/`. The latter mirrors kings step1's raw-pages artifact and feeds the disambiguation step's front-matter acronym parser, which needs the original "ACR    Long Form" column layout. Poppler `pdftotext` CLI with tesseract OCR fallback. A normal rerun backfills `plan_txts_raw_pages/` for PDFs converted before this artifact existed. |
| `02_cleaningtxt.py` | Python | Filters non-prose pages (maps, figures, tables, TOCs) from the raw TSVs via density heuristics (punctuation, numeric, whitespace, length). Outputs cleaned parquet files to `plan_txts_clean/`; row count is preserved so pages still align with the source PDF. |
| `03_textnet_parse_and_extract.R` | R | Loads cleaned parquet text, builds a spaCy entity ruler from all six dictionaries in `code/dicts/` (via the schema-aware loader in `utils.R`) **plus deterministically doc-mined acronym full-names** (front-matter glossaries + in-text parentheticals, via `mine_acronyms()`), plus any optional per-Region_Year JSON dicts, runs spaCy `en_core_web_trf` via textNet, groups parsed output by Region_Year, and extracts entity co-occurrence networks. Outputs one RDS per Region_Year to `raw_extracted_networks/` plus a combined `raw_extracts.RDS`. Requires the `spacy-env` conda env. |
| `04_disambiguate_nodelists.R` | R | **Disambiguation pass** (mirrors kings step4). For each Region_Year, builds an alias→canonical map by stacking (1) doc-mined acronyms — the shared `mine_acronyms()` helper (`find_intext_acronyms()` on the clean text + `extract_front_matter_acronyms()` on the raw pages), the same code that enriches the parse step's ruler — pooled across the Region_Year's PDFs, and (2) the alias links from all six dictionaries. Resolves duplicate keys (longest canonical wins), normalizes surfaces via `clean_entities()`, snapshots the pre-disambig name as `raw_entity_name`, then runs `textNet::disambiguate()`. Outputs to `disambiguated_extracted_networks/` plus a combined `disambiguated_extracts.RDS`. |
| `05_build_igraphs.R` | R | Builds igraph objects from the disambiguated extracts (port of kings step5). Per Region_Year writes a **multiplex** directed graph (one edge per SVO triple, verb attributes preserved) and a **uniplex** weighted graph (parallel edges collapsed, `weight` = count). Drops NA-endpoint edges and <2-letter names; keeps all nodes (no-edge nodes become isolates). Outputs to `igraph_objects/multiplex/` and `igraph_objects/uniplex/`. |
| `06_audit_pipeline.R` | R | Per-Region_Year retention audit (port of kings audit). Per-PDF stages (PDF pages, clean rows/non-blank) are aggregated up to Region_Year; extract/disambig/graph stages are per Region_Year. Writes `output/pipeline_audit.csv`. Optional QA — run any time after the extract step. |
| `XX_find_duplicate_pdfs.py` | Python | **Side utility, not a pipeline stage.** Detects duplicate PDFs within the same Region_Year by MD5 hash; writes a report to `tijuanabox/core_data/duplicate_pdfs.csv`. Run with `--delete` to remove duplicates after manual review (typically right after `00_scraping.R`). It does not catch URL-encoding twins; use `XX_remove_twin_pdfs.R` for those. |
| `XX_remove_twin_pdfs.R` | R | **Side utility, not a pipeline stage.** Finds "twin" PDFs whose names differ only by URL-encoding or punctuation (`%20`, `+`, `-`, `_`), confirms they are byte-identical by MD5, and quarantines the non-kept copy plus its derived files (see below). Run from the repo root; `DRY_RUN` / `DELETE` flags at the top. |
| `XX_quarantine_gba_irwmp.R` | R | One-off record of the Region_08_2007 GBA-IRWMP quarantine (the two PDFs differ, so `XX_remove_twin_pdfs.R` skips them). |

Unprefixed files in `code/`: `_config.R` and `utils.R` (sourced helpers),
`run_pipeline.sh` (the run wrapper), `README.md`, and the `dicts/` directory.
(`pdftotext_py.py` is a legacy variant of `01_pdftotext.py` and is not part of
the run order.)

---

## Dictionaries (`code/dicts/`)

Six curated dictionaries, copied from the kings `core_code` pipeline and used by
both the parse step (entity ruler) and the disambiguation step (alias map). The
canonical list and the schema-aware loaders live in `code/utils.R` (`DICT_KEYS`).

| dictionary | build script | schema | covers |
|---|---|---|---|
| `water_entity_dictionary.csv` | `build_water_entity_dictionary.ipynb` | `all_names` | CA water governance entities (agencies, districts, tribes, NGOs) |
| `water_infrastructure_dictionary.csv` | `build_water_infrastructure_dictionary.ipynb` | `all_names` | dams, canals, aqueducts, treatment plants (with operator) |
| `water_bodies_dictionary.csv` | `build_water_bodies_dictionary.ipynb` | `all_names` | rivers, lakes, basins, aquifers, watersheds |
| `water_gsa_dictionary.csv` | `build_water_gsa_dictionary.ipynb` | `all_names` | DWR i03 GSAs (live fetch) |
| `ca_utilities_dictionary.csv` | `build_ca_utilities_dictionary.ipynb` | `all_names` | CA water + electric utilities (live fetch + supplement) |
| `gov_entities_dict.csv` | `build_gov_entities_dict.R` | `State, Agency, Abbr` | federal + CA state + local government agencies |

A dictionary entry only contributes to **disambiguation** if it links two
surface forms (alias ↔ canonical); single-name rows feed the **entity ruler**
only. The loaders enforce this automatically. Dictionary creation is **not** part
of the numbered run order — regenerate occasionally (when sources / corpus
change). The builders use `DICTS_DIR = "."` / `DICTS_DIR <- "."`, so run them
from inside `code/dicts/`:

```bash
cd code/dicts && Rscript build_gov_entities_dict.R
cd code/dicts && python3 -c "import json;nb=json.load(open('build_water_gsa_dictionary.ipynb'));exec('\n'.join(''.join(c['source']) for c in nb['cells'] if c['cell_type']=='code'))"
```

`build_gov_entities_dict.R` reads `govscienceuseR_agencies.RDS` and
`govsci_custom_abbreviations.csv` (both in `code/dicts/`).

### Per-Region_Year dictionaries (`extract_region_dictionaries.py`) — optional

`code/dicts/extract_region_dictionaries.py` scans the raw text for
acronym/glossary sections, sends detected pages to the Claude API, and writes a
flat JSON term list per Region_Year to `tijuanabox/core_data/dictionaries/`. The
parse step loads these as entity-ruler terms if present.

**This is now optional and largely superseded.** The deterministic
`mine_acronyms()` path (front-matter glossary tables + in-text parentheticals)
already feeds the entity ruler at parse time and the disambiguation map — for the
common case of tabular glossaries, the Claude step re-derives names the regex
extractors already produce for free. Its only unique value is **non-tabular /
narrative glossaries** the deterministic row parser can't read. The pipeline does
**not** depend on it. To decide whether to keep it, diff its term list against
the parse step's `mine_acronyms()` names on a few Region_Years; if there's little
the regex misses, you can drop it. Run only if you want that extra coverage:

```bash
ANTHROPIC_API_KEY=… python3 code/dicts/extract_region_dictionaries.py
```

> The earlier `output/water_*.csv` dictionaries are superseded by `code/dicts/`
> and can be deleted.

---

## Run Order

```
code/00_scraping.R
code/XX_find_duplicate_pdfs.py         # side utility: review duplicates before proceeding
code/XX_remove_twin_pdfs.R             # side utility: quarantine %20/underscore twins (DRY_RUN first)
code/01_pdftotext.py
code/02_cleaningtxt.py
code/03_textnet_parse_and_extract.R    # requires spacy-env conda env
code/04_disambiguate_nodelists.R
code/05_build_igraphs.R
code/06_audit_pipeline.R               # optional QA, run any time after extract
```

PDF extraction and cleaning (01–02) can be run incrementally as new PDFs arrive.
Parsing through graph building (03–05) should be re-run when new Region_Years are
added. Region dictionaries (`code/dicts/extract_region_dictionaries.py`) are
regenerated separately, before the parse step, only when the corpus changes.

### `run_pipeline.sh`

`code/run_pipeline.sh` queues the steps in order, captures a single timestamped
log to `tijuanabox/core_data/pipeline_run_logs/`, and tees output to the terminal.
Run it from the repo root:

```bash
./code/run_pipeline.sh                  # default: 01, 02, 03, 04, 05 + audit (06)
./code/run_pipeline.sh 03 04            # subset, in the given order (prefix or full name)
./code/run_pipeline.sh --with-scrape    # prepend 00_scraping.R
./code/run_pipeline.sh --clobber        # CLOBBER=1 everywhere
./code/run_pipeline.sh --testing        # TESTING=1 (first TESTING_N Region_Years, end-to-end)
./code/run_pipeline.sh --no-audit       # skip the audit at the end

nohup ./code/run_pipeline.sh --with-scrape &   # detach; survives logout
```

The default sequence is the document → graph pipeline. `00_scraping.R` (network
download, via `--with-scrape`) and `XX_find_duplicate_pdfs.py` (manual dedupe
review) are **not** in the default — run them explicitly by listing them. Steps
run sequentially and a failure halts the run (the audit failing is non-fatal);
flags become the `CLOBBER` / `TESTING` env vars from `_config.R`.

---

## Configuration & flags (`code/_config.R`)

Cross-step settings live in `code/_config.R` (ported from kings), sourced by
every R step via `utils.R`. Defaults are baked in; override any of them from the
shell with an environment variable. The Python preprocessing steps read the same
`CLOBBER` / `TESTING` / `TESTING_N` variables, so the toggles are uniform across
the whole pipeline.

| Env var | R variable | Default | Used by |
|---|---|---|---|
| `CLOBBER` | `CLOBBER` | `FALSE` | 01–05 (re-run even if output exists) |
| `TESTING` | `TESTING` | `FALSE` | 01–05 (restrict to the first TESTING_N Region_Years) |
| `TESTING_N` | `TESTING_N` | `5` | 01–05 (number of Region_Years in the TESTING subset) |
| `MIN_PAGE_CHARS` | `MIN_PAGE_CHARS` | `200` | 03 (drop short pages before parsing) |
| `PARSE_WORKERS` | `PARSE_WORKERS` | `1` | 03 (`cl` passed to `textnet_extract`) |
| `SPACY_ENV` | `SPACY_ENV` | `"spacy-env"` | 03 (conda env name or python binary path) |
| `WRITE_TRIES` | `WRITE_TRIES` | `6` | 01, 02, R `atomic_write` (retry count for cloud-FS write timeouts) |
| `WRITE_BASE_DELAY` | `WRITE_BASE_DELAY` | `3` | 01, 02, R `atomic_write` (backoff base seconds: 3,6,12,24,48) |

```bash
CLOBBER=1 Rscript code/04_disambiguate_nodelists.R           # rebuild everything
TESTING=1 TESTING_N=3 Rscript code/03_textnet_parse_and_extract.R
CLOBBER=1 python3 code/01_pdftotext.py
```

(`extract_region_dictionaries.py` honors `CLOBBER` (default FALSE — set
`CLOBBER=1` to overwrite existing dict files) and has its own `TEST_N_REGIONS`
/ `TEST_MAX_FILES` subset knobs.)

`_config.R` also defines crash-safe `atomic_write()` / `atomic_saveRDS()` (outputs
go to a `.tmp` file and are renamed on success, so an interrupted run never leaves
a half-written file that a later rerun would skip). `utils.R` adds the dictionary
loaders (`DICT_KEYS`, `load_dict_terms`, `load_alias_pairs`, `build_global_dict`),
the shared `mine_acronyms()` (used by both the parse and disambiguation steps),
and `region_year_key()`.

---

## Filename Convention

The intended convention is underscores, no spaces. The Region_Year prefix format
is `Region_XX_YYYY` (e.g., `Region_07_2020`), enforced at download time in
`00_scraping.R`. Per-Region_Year artifacts are named `extract_<Region_Year>.RDS`.

Some PDFs were downloaded before sanitizing was added, or added by hand, and had
URL-encoded names (`%20`, `+`, `%28`/`%29`). These were renamed on 2026-12-03
(old and new names in `tijuanabox/core_data/filename_renames.csv`), so every
file in `plan_pdfs/` and the four derived folders now follows the convention.
`sanitize_filename()` in `00_scraping.R` URL-decodes and converts `+` and all
whitespace to `_`, so new downloads cannot reintroduce them.
Stages 01 and
02 do not rename files, so a name carries through every derived folder
unchanged. Per-document derived files share the PDF's exact stem and differ only
by extension: `plan_pdfs/*.pdf`, `plan_txts_raw/*.txt`,
`plan_txts_raw_pages/*.parquet`, `plan_txts_clean/*.parquet`,
`parsed_files/*.parquet`.

The region number is zero-padded to two digits so prefixes sort numerically
(`Region_02_` before `Region_10_`). Padding is applied in `00_scraping.R` and
mirrored in the `IRWM_Region` column of `planlinks.csv`. Two regions are
deliberate exceptions: `Region_10B_` (a subregional plan with a letter suffix)
and `Region_NA_` (a stray file with no `planlinks.csv` entry). Readers match
`Region_[^_]+_[0-9]{4}`, so they tolerate all three forms.

---

## Duplicate PDFs (twins)

Full findings, per-pair table and open items are in `DUPLICATES.md`. Summary of
the process:

**What the problem is.** The same PDF can exist twice under names that differ only
in URL-encoding or punctuation, e.g. `..._Appendix%20C_...pdf` and
`..._Appendix_C_...pdf`. Two files are twins when their *normalized stem* matches:
URL-decode, drop the extension, lowercase, collapse non-alphanumerics to `_`
(`normalize_doc_stem()` in `utils.R`; the same rule is in `XX_remove_twin_pdfs.R`).
37 twin pairs were found, in 12 Region_Years (02_2007, 02_2013, 02_2019, 07_2005,
08_2007, 15_2020, 17_2013, 17_2018, 24_2019, 27_2006, 44_2019, 45_2007). The
pair numbers used in `DUPLICATES.md` (1-37) are just row labels, unrelated to
region numbers.

**Why it matters.** Stage 03 row-binds all parsed files of a Region_Year before
extracting the network, so both copies of a twin contribute the same edges and
every dyad weight in that Region_Year is inflated (Region_17_2013: weights
exactly doubled). Stage 03 has a guard that drops duplicate-stem files, but the
saved extracts in `raw_extracted_networks/` (July 2026) predate or did not use it,
and they stay doubled until stage 03 is rerun with `CLOBBER=1` and stages 04-08
are rerun after it.

**What was done.**

1. Identify twins by normalized stem and compare MD5s. 36 pairs are
   byte-identical. Pair 17 (Region_08_2007 GBA-IRWMP vs GBA_IRWMP) is not
   identical (different files, 19.95 vs 23.18 MB), so it is a version choice
   rather than a duplicate; the corpus keeps `GBA_IRWMP`.
2. `XX_remove_twin_pdfs.R` keeps one copy per identical pair (preferring a name
   with no `%` or `+`, then none with `-`, then alphabetical) and **moves** the
   other, plus its same-stem files in the four derived folders, to
   `tijuanabox/core_data/_quarantine_twins/<folder>/`. Nothing is deleted unless
   `DELETE <- TRUE`. `XX_quarantine_gba_irwmp.R` does the same for the hyphen-named
   GBA files.
3. Every moved file is logged in `_quarantine_twins/quarantine_manifest.csv`
   (`folder`, `path`, `quarantined_to`, `moved`). To restore, move a file back
   from `_quarantine_twins/<folder>/` to `tijuanabox/core_data/<folder>/`.

**What the scripts do not do.** They do not touch `raw_extracted_networks/`,
`disambiguated_extracted_networks/`, `igraph_objects/` or the combined `.RDS`
files, and they do not fix filename sanitizing in stages 01-02.

**To run after new PDFs are added.** Set `DRY_RUN <- TRUE` in
`XX_remove_twin_pdfs.R`, source it from the repo root and review the reported
pairs and skipped (non-identical) pairs, then set `DRY_RUN <- FALSE`. The manifest
is appended to, never overwritten, and is left alone when nothing is moved.

---

## textNet dependency

The disambiguation step requires a textNet build that exports
`find_intext_acronyms()`, `extract_front_matter_acronyms()`, and the current
`disambiguate()` signature (textNet ≥ 1.0.1). Verify with
`packageVersion("textNet")` and `exists("extract_front_matter_acronyms")` after
`library(textNet)`.
