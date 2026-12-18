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

The unit of analysis is **Region_Year** (e.g., `Region_7_2020`). Individual PDFs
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
| `00_scraping.R` | R | Downloads IRWM plan PDFs from URLs in `planlinks.csv` into `tijuanabox/core_data/plan_pdfs/` with Region_Year filename prefixes. Filenames are sanitized (spaces → underscores) at download time. |
| `01_pdftotext.py` | Python | Converts PDFs in `plan_pdfs/` to two artifacts: a **reading-order** TSV (`page\ttext`, `pdftotext` without `-layout`, so two-column pages aren't interleaved) in `plan_txts_raw/`, read by step 02; and a **layout-preserved per-page parquet** (`page`, `raw_text`, `source`) in `plan_txts_raw_pages/`, which mirrors kings step1's raw-pages artifact and feeds the front-matter acronym parser and `extract_region_dictionaries.py`, both of which need the original "ACR    Long Form" column layout. Pages with an empty text layer get a cheap low-resolution image check first: blank pages and figures, maps, photos and colour charts are skipped, and only pages that look like scanned text are OCR'd (`pdftoppm` + `tesseract` CLI, parallel per page). Pages whose text layer is garbled (font with no Unicode map) are OCR'd too. OCR output that is mostly non-dictionary words (lab reports, data tables, line charts) is discarded. `source` records what happened to each page (`text`, `ocr`, `ocr_garbled`, `ocr_rejected`, `figure`, `blank`, …). Outputs carry a version tag, so a normal rerun rebuilds any written by an older version of the script (or without OCR). `OCR=0` skips OCR. |
| `02_cleaningtxt.py` | Python | Filters non-prose pages (maps, figures, tables, TOCs) from the raw TSVs via density heuristics (punctuation, numeric, whitespace, length). Outputs cleaned parquet files to `plan_txts_clean/`; row count is preserved so pages still align with the source PDF. |
| `03_textnet_parse_and_extract.R` | R | Loads cleaned parquet text, builds a spaCy entity ruler from all six dictionaries in `code/dicts/` (via the schema-aware loader in `utils.R`) **plus deterministically doc-mined acronym full-names** (front-matter glossaries + in-text parentheticals, via `mine_acronyms()`), plus any optional per-Region_Year JSON dicts, keeps only proper nouns among the mined/regional terms (`proper_noun_terms()`: a term is dropped if more than `RULER_MAX_LOWER_SHARE` of its corpus occurrences are all-lowercase, e.g. "sea level rise"; dropped and flagged terms go to `core_data/dictionaries/ruler_flagged_terms.csv`), labels each ruler term with a standard spaCy type (`build_dict_labels()`: dictionary terms by dictionary and row type, e.g. water bodies → LOC, infrastructure → FAC, statutes → LAW, everything else ORG; `head_word_labels()`: other terms by last word, e.g. "... District" → ORG, "... Act" → LAW; terms with no label are left to spaCy and listed in `ruler_unlabeled_terms.csv`; textNet's structural organization patterns are also labelled ORG), runs spaCy `en_core_web_trf` via textNet, groups parsed output by Region_Year, and extracts entity co-occurrence networks. Outputs one RDS per Region_Year to `raw_extracted_networks/` plus a combined `raw_extracts.RDS`. Requires the `spacy-env` conda env. |
| `04_disambiguate_nodelists.R` | R | **Within-plan alias rewriting** (mirrors kings step4). For each Region_Year, builds an alias→canonical map by stacking (1) doc-mined acronyms — the shared miners in `utils.R` (front-matter glossaries + in-text parentheticals), the same code that enriches the parse step's ruler — pooled across the Region_Year's PDFs, and (2) the alias links from all six dictionaries (minus aliases more specific than their canonical by a direction word, e.g. "Upper Sacramento River"). When one alias has several expansions, the plan's own acronym definition wins; otherwise the expansion observed in the plan's text wins; if none or several are observed, the alias is left as written (kings rule; replaces "longest wins"). Normalizes surfaces via `clean_entities()`, snapshots the pre-disambig name as `raw_entity_name`, runs `textNet::disambiguate()`. Outputs to `disambiguated_extracted_networks/` plus `disambiguated_extracts.RDS`, and an alias audit per Region_Year in `entity_resolution/alias_maps/` (source, exact hit, `bare_alias` flag). |
| `04b_build_entity_crosswalk.R` | R | **Entity crosswalk** (deterministic). Groups surface variants of the same name within a region across its plan years, then cautiously across regions; flags generic referents; links subunits to parents; writes borderline pairs for review. See [Disambiguation tiers](#disambiguation-tiers). Outputs to `entity_resolution/`: `entity_crosswalk.csv`, `review_candidates.csv`, `precision_sample.csv`, `cluster_log.csv`. Always rebuilds. |
| `04c_llm_screen_candidates.py` | Python | **Optional, paid: Claude pre-screen** of `review_candidates.csv` under the nominal-evidence rules (`pilot N`, `submit`/`collect` via the Batches API, `queue`, `promote`, `status`, `dry-run`). Claude's merge calls go to `human_review_queue.csv`; only promoted decisions reach `code/dicts/entity_overrides.csv`. Not in the default run sequence. Needs `ANTHROPIC_API_KEY` (or `ant auth login`). |
| `04d_apply_crosswalk.R` | R | Applies the crosswalk to the disambiguated extracts: rewrites names to cluster labels (`RESOLVE_LEVEL=corpus` default, or `region`), aggregates collapsed nodes, and adds `region_entity_id`, `corpus_entity_id`, `parent_id`/`parent_label`, `is_generic`, `match_tier`, `pre_xwalk_name`. Outputs to `resolved_extracted_networks/` plus `resolved_extracts.RDS`. Always rebuilds. |
| `05_build_igraphs.R` | R | Builds igraph objects from the resolved extracts (04d; port of kings step5). Crosswalk columns ride along as vertex attributes; generic nodes are kept (filter on `is_generic` downstream). Per Region_Year writes a **multiplex** directed graph (one edge per SVO triple, verb attributes preserved) and a **uniplex** weighted graph (parallel edges collapsed, `weight` = count). Drops NA-endpoint edges and <2-letter names; keeps all nodes (no-edge nodes become isolates). Outputs to `igraph_objects/multiplex/` and `igraph_objects/uniplex/`. |
| `06_audit_pipeline.R` | R | Per-Region_Year retention audit (port of kings audit). Per-PDF stages (PDF pages; OCR'd, OCR-rejected and skipped pages from step 01; clean rows/non-blank) are aggregated up to Region_Year; extract/disambig/graph stages are per Region_Year. Writes `output/pipeline_audit.csv`. Optional QA — run any time after the extract step. |
| `XX_find_duplicate_pdfs.py` | Python | **Side utility, not a pipeline stage.** Detects duplicate PDFs within the same Region_Year by MD5 hash; writes a report to `tijuanabox/core_data/duplicate_pdfs.csv`. Run with `--delete` to remove duplicates after manual review (typically right after `00_scraping.R`). |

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

`code/dicts/extract_region_dictionaries.py` scans the layout-preserved raw page text for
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
code/01_pdftotext.py
code/02_cleaningtxt.py
code/03_textnet_parse_and_extract.R    # requires spacy-env conda env
code/04_disambiguate_nodelists.R
code/04b_build_entity_crosswalk.R
code/04c_llm_screen_candidates.py      # optional, paid; review loop (see below)
code/04d_apply_crosswalk.R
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
./code/run_pipeline.sh                  # default: 01, 02, 03, 04, 04b, 04d, 05 + audit (06)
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

## Disambiguation tiers

Ground rules: **precision over recall** (an unmerged duplicate is better than a
false merge) and **nominal evidence only** (names are grouped because their
strings show they are the same: spelling, format, word order, elaboration, a
subunit name; never because of outside knowledge that differently named things
are the same organization). Matching rules live in `code/entity_matching.R`;
token lists and blocks in `code/utils.R` ("Entity matching").

| layer | scope | what it does |
|---|---|---|
| 04 | one plan (Region_Year) | acronyms the plan defines, curated dictionary aliases |
| 04b tier 1 | one region, all years | **auto:** same merge key (case, punctuation, possessive, "the", dangling "and/of"), spacing, same dictionary row, confident typo (rare non-word vs. common known word), "County of X" = "X County". **parent link** (not a merge): `<parent> + board/committee/division/...` or `board_of_directors_of_<parent>`. **review:** word order, plurals, other small edits, truncations, elaborations, "California X" vs "X" |
| 04b tier 2 | across regions | only distinctive names (a proper/place token) and dictionary-anchored names are eligible; role-only names (`rwmg`, `regional_board`) and non-dictionary places stay region-scoped. **auto:** same dictionary anchor; same merge key for statewide laws, "City of X"/"X County", or ORG names with ≥3 content tokens. Everything else → review |
| 04c | review pairs | Claude classifies SAME / SUBUNIT / DIFFERENT / UNSURE; a human checks the merge calls |

**Never merged:** names differing in a number, letter or roman numeral
(`section_2422`/`2642`, `regional_board_1`/`2`), a direction word
(north/south/upper/lower), or type family (organization vs. place vs. law);
generic referents (`project`, `we`, `region`, `county`, `participating_agencies`,
and names opening with an indefinite word such as `an_area_of_interest`). Generic
names keep one node per plan: their ids are scoped to the Region_Year
(`Region_01_2013::project`), so they are never grouped across plans.
Clusters with two different dictionary entities, an override `no_merge` pair,
or more than `XWALK_MAX_CLUSTER` (25) members are broken up (`cluster_log.csv`).

**Review loop:**

```bash
Rscript code/04b_build_entity_crosswalk.R            # writes review_candidates.csv
python3 code/04c_llm_screen_candidates.py pilot 50   # read the reasons first
python3 code/04c_llm_screen_candidates.py submit     # then the rest, as a batch
python3 code/04c_llm_screen_candidates.py collect    # once the batch has ended
python3 code/04c_llm_screen_candidates.py queue      # -> human_review_queue.csv
#   fill human_decision: merge / no_merge / parent_a / parent_b / generic / skip
python3 code/04c_llm_screen_candidates.py promote    # -> code/dicts/entity_overrides.csv
./code/run_pipeline.sh 04b 04d 05                    # apply
```

The queue holds every cross-region merge call plus a random sample from each
within-region stratum (`review_group`): `region_sample` (non-plural pairs,
`REVIEW_SAMPLE_N` = 200) and three singular/plural strata of `PLURAL_SAMPLE_N`
(40) each: `plural_inner` (plural word inside the name), `plural_head_geo`
(plural last word is a geographic feature) and `plural_head_other`. A
stratum's unsampled calls are accepted only if its sample is fully decided and
Claude's precision on it is at least `ACCEPT_PRECISION` (0.97). If a stratum
fails, `FULL_REVIEW=<stratum> ... queue` puts all of its calls in the queue. Hand decisions can also be added to
`entity_overrides.csv` directly (`name_a, region_a, name_b, region_b,
decision, source, note`; blank region = any; `parent` means name_a is the
parent of name_b). Overrides win over every automatic rule.

**Checks:** `Rscript code/tests/test_entity_matching.R` (fixture pairs that
must / must not merge); hand-label `precision_sample.csv` (random auto-merged
pairs per rule) — the target is ≥98% per rule, and a rule below that should be
demoted to review.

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
| `OCR` | — | `1` | 01 (`OCR=0` skips OCR of scanned/garbled pages) |
| `OCR_WORKERS` | — | CPU cores − 2 | 01 (parallel text extraction + OCR processes) |
| `PARSE_WORKERS` | `PARSE_WORKERS` | `1` | 03 (`cl` passed to `textnet_extract`) |
| `SPACY_ENV` | `SPACY_ENV` | `"spacy-env"` | 03 (conda env name or python binary path) |
| `WRITE_TRIES` | `WRITE_TRIES` | `6` | 01, 02, R `atomic_write` (retry count for cloud-FS write timeouts) |
| `WRITE_BASE_DELAY` | `WRITE_BASE_DELAY` | `3` | 01, 02, R `atomic_write` (backoff base seconds: 3,6,12,24,48) |
| `XWALK_MAX_CLUSTER` | `MAX_CLUSTER` (04b) | `25` | 04b (larger within-region clusters are broken up) |
| `XWALK_SAMPLE_PER_RULE` | `SAMPLE_PER_RULE` (04b) | `150` | 04b (pairs per rule in `precision_sample.csv`) |
| `RESOLVE_LEVEL` | `LEVEL` (04d) | `corpus` | 04d (`region` = within-region merges only) |
| `CLAUDE_MODEL` / `CLAUDE_EFFORT` | — | `claude-haiku-5-5` / `medium` | 04c |
| `REVIEW_SAMPLE_N` / `ACCEPT_PRECISION` | — | `200` / `0.97` | 04c (`queue` / `promote`) |
| `PLURAL_SAMPLE_N` | — | `40` | 04c (`queue`: sample size per singular/plural stratum) |
| `FULL_REVIEW` | — | *(empty)* | 04c (`queue`: comma-separated strata to queue in full, e.g. after a failed sample) |
| `SKIP_RULES` | — | `cross_region_exact` | 04c (rules never screened; an identical name across regions gives the model nothing to compare, so those names stay unmerged across regions) |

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
loaders (`DICT_KEYS`, `load_dict_terms`, `load_alias_pairs`, `build_global_dict`, `build_dict_labels`, `head_word_labels`),
the shared `mine_acronyms()` (used by both the parse and disambiguation steps),
and `region_year_key()`.

---

## Filename Convention

All filenames use underscores, no spaces. The Region_Year prefix format is
`Region_X_YYYY` (e.g., `Region_7_2020`), enforced at download time in
`00_scraping.R`. Per-Region_Year artifacts are named `extract_<Region_Year>.RDS`.

---

## textNet dependency

The disambiguation step requires a textNet build that exports
`find_intext_acronyms()`, `extract_front_matter_acronyms()`, and the current
`disambiguate()` signature (textNet ≥ 1.0.1). Verify with
`packageVersion("textNet")` and `exists("extract_front_matter_acronyms")` after
`library(textNet)`.
