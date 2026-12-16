# disambiguate_nodelists.R
# Disambiguates entity names in the per-Region_Year extracts produced by
# textnet_parse_and_extract.R. Input and output are both textnet_extract
# objects (lists with $edgelist + $nodelist as data.tables); the output is
# the same object with surface variants of entity names rewritten to
# canonical forms.
#
# This mirrors the kings core_code step4 disambiguation pass, simplified for
# the IRWM corpus: the per-GSP "agency_nicknames" source (which depends on
# the SGMA portal manifest + GSA metadata) is dropped, because tijuana has no
# such metadata. The two remaining sources are doc-mined acronyms and the
# curated dictionaries.
#
# Graph construction, filtering of incomplete edges, weighting, etc. live in
# build_igraphs.R — this script is intentionally just the disambig pass so
# downstream consumers can choose their own filtering and graph-build options.
#
# Inputs:
#   raw_extracted_networks/extract_<Region_Year>.RDS   (from parse step)
#       textnet_extract list: $edgelist + $nodelist as data.tables
#   plan_txts_clean/<Region_Year>_<rest>.parquet       (cleaned text)
#       per-PDF; mined for parenthetical acronyms via find_intext_acronyms()
#   plan_txts_raw_pages/<Region_Year>_<rest>.parquet   (newline-preserved)
#       per-PDF; mined for front-matter acronym tables via
#       extract_front_matter_acronyms()
#   code/dicts/*.csv (all six)                          (alias -> canonical)
#
# Outputs:
#   disambiguated_extracted_networks/extract_<Region_Year>.RDS
#       textnet_extract object with entity names canonicalized; nodelist
#       gains raw_entity_name preserving the pre-disambig surface form.
#   disambiguated_extracts.RDS  (combined list, parity with raw_extracts.RDS)
#   entity_resolution/alias_maps/<Region_Year>.csv
#       the alias -> canonical map actually used, with provenance (source =
#       acronym_frontmatter / acronym_intext / dict:<key> /
#       unresolved_collision), exact_hit and bare_alias flags. Read by 04b.
#
# Run from the repo root:  Rscript code/04_disambiguate_nodelists.R
# Flags (CLOBBER, TESTING, TESTING_N) come from code/_config.R (sourced via
# utils.R). Override from the shell, e.g. CLOBBER=1 Rscript code/04_*.R

library(stringr)
library(data.table)
library(textNet)
library(arrow)

source("code/utils.R")   # DICT_KEYS, build_global_dict(), region_year_key(),
                         # clean_entities() helpers, atomic_saveRDS()

# === Paths ===
raw_dir        <- "tijuanabox/core_data/raw_extracted_networks"
clean_dir      <- "tijuanabox/core_data/plan_txts_clean"
raw_pages_dir  <- "tijuanabox/core_data/plan_txts_raw_pages"
out_dir        <- "tijuanabox/core_data/disambiguated_extracted_networks"
alias_dir      <- "tijuanabox/core_data/entity_resolution/alias_maps"
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
dir.create(alias_dir, recursive = TRUE, showWarnings = FALSE)

try_drop <- "^US_|^U_S_|^United_States_|^UnitedStates_"

# === Enumerate inputs / to-do subset ===
extract_files <- sort(list.files(raw_dir, pattern = "\\.RDS$", full.names = TRUE))
extract_files <- testing_filter(extract_files)   # first TESTING_N Region_Years when TESTING
if (length(extract_files) == 0L) {
  stop("No extracts found in ", raw_dir,
       ". Run code/textnet_parse_and_extract.R first.")
}
# Region_Year key for each extract file. The parse step names these
# extract_<Region_Year>.RDS where <Region_Year> is exactly the Region_X_YYYY
# group key, so stripping the prefix/suffix yields the same key form that
# region_year_key() extracts from the member clean/raw-pages parquets below
# (used to gather a Region_Year's PDFs for acronym mining). If extract naming
# ever gains a suffix, switch this to region_year_key() to keep them aligned.
ry_keys   <- sub("^extract_", "", str_remove(basename(extract_files), "\\.RDS$"))
out_paths <- file.path(out_dir, basename(extract_files))

todo_idx <- if (CLOBBER) seq_along(extract_files) else which(!file.exists(out_paths))
n_skipped <- length(extract_files) - length(todo_idx)
if (n_skipped > 0L) {
  message("Skipping ", n_skipped, " Region_Year(s) with existing disambiguated ",
          "extracts (set CLOBBER=1 to rebuild).")
}
if (length(todo_idx) == 0L) {
  message("Nothing to do; all disambiguated extracts already present.")
}

# === Global alias -> canonical dictionary (built once) ===
# Only dictionary rows that link an alias to a *different* canonical
# contribute; single-name rows and self-mappings are filtered inside
# build_global_dict(). See code/utils.R.
message("Building global dictionary from ", length(DICT_KEYS), " dict(s)...")
global_dict <- build_global_dict()
message("  global_dict: ", nrow(global_dict), " alias->canonical pair(s)")

# === Acronym mining (per Region_Year) ===
# Uses the shared miners in utils.R (extract_front_matter_acronyms() on the
# raw pages + find_intext_acronyms() on the clean text, front-matter winning
# on collision). The same code feeds the parse step's entity ruler, so the
# two stages stay in sync. Here we gather the Region_Year's member PDFs, mine
# them, and tag each acronym with where it was found (for the alias audit).
ry_member_files <- function(ry) {
  clean_files <- list.files(clean_dir, pattern = "\\.parquet$", full.names = TRUE)
  clean_files <- clean_files[!is.na(region_year_key(clean_files)) &
                             region_year_key(clean_files) == ry]
  rawpg_files <- list.files(raw_pages_dir, pattern = "\\.parquet$", full.names = TRUE)
  rawpg_files <- rawpg_files[!is.na(region_year_key(rawpg_files)) &
                             region_year_key(rawpg_files) == ry]
  if (length(clean_files) == 0L) {
    warning("No cleaned parquet(s) for ", ry, " in ", clean_dir,
            " — acronym mining limited to front-matter (if any).")
  }
  if (length(rawpg_files) == 0L) {
    warning("No raw-pages parquet(s) for ", ry, " in ", raw_pages_dir,
            " — front-matter acronyms skipped. Re-run code/01_pdftotext.py to ",
            "populate raw pages.")
  }
  list(clean = clean_files, rawpg = rawpg_files)
}

mine_acronyms_for_ry <- function(files) {
  fm <- mine_frontmatter_acronyms(files$rawpg)
  il <- mine_intext_acronyms(lapply(files$clean, function(f) arrow::read_parquet(f)$text))
  mined <- combine_acronyms(fm, il)
  fm_acr <- if (nrow(fm)) textNet::clean_entities(fm$acronym) else character(0)
  mined[, source := fifelse(acronym %in% fm_acr, "acronym_frontmatter", "acronym_intext")]
  mined
}

# One string holding the Region_Year's cleaned text and raw pages (the raw
# pages keep front-matter glossaries that step 02 may drop). Used to decide
# which expansion of a colliding alias the plan actually uses.
plan_text <- function(files) {
  txt <- c(unlist(lapply(files$clean, function(f) arrow::read_parquet(f)$text)),
           unlist(lapply(files$rawpg, function(f) arrow::read_parquet(f)$raw_text)))
  paste(txt[!is.na(txt)], collapse = "\n")
}

# Whole-word, case-insensitive regex for a concatenated entity name in prose
# (any punctuation/whitespace between tokens; U.S.-style dotted initialisms).
# Ported from kings step4.
name_regex <- function(x) {
  toks <- strsplit(x, "_", fixed = TRUE)[[1]]
  toks <- stringr::str_escape(toks[nzchar(toks)])
  inits <- grepl("^[A-Z]{2,5}$", toks)
  toks[inits] <- vapply(strsplit(toks[inits], ""), paste, character(1), collapse = "\\.?")
  paste0("(?i)\\b", paste(toks, collapse = "[^[:alnum:]]+"), "\\b")
}

# Resolve one alias (`from`) that maps to several expansions. Ported from the
# kings step4 rule, which replaced "longest expansion wins": two sources can
# expand the same acronym to different organizations, and the longer one is
# not the likelier one.
#   1. Candidates that are the same organization (org_group_key) count as
#      one; the longest spelling of the group is used.
#   2. If exactly one group was defined by this plan's own acronym mining,
#      it wins (the plan's own definition is authoritative).
#   3. Otherwise, if exactly one group is observed in the plan's text, it
#      wins.
#   4. Otherwise (none or several observed) the alias is left as written.
# Losing candidates are dropped, not aliased to the winner.
# Organization key for collision grouping: the merge key, with a California_/
# State_of_California_/US_ prefix folded onto the bare name only when a single
# such prefix occurs among the candidates (kings group_orgs): CDPH ->
# Department_of_Public_Health and California_Department_of_Public_Health is
# one organization, but US_ and California_X stay two.
org_group_key <- function(to) {
  k      <- normalize_name_key(to)
  prefix <- stringr::str_extract(k, "^(state_of_california|california|united_states|us)_")
  bare   <- ifelse(is.na(prefix), k, substring(k, nchar(prefix) + 1L))
  org    <- k
  for (b in unique(bare)) {
    pre_b <- unique(prefix[bare == b & !is.na(prefix)])
    if (length(pre_b) <= 1L) org[bare == b] <- b
  }
  org
}

resolve_dup_from <- function(cands, get_txt) {
  grp <- split(cands, org_group_key(cands$to))
  if (length(grp) > 1L) {
    mined <- vapply(grp, function(g) any(startsWith(g$source, "acronym_")), logical(1))
    if (sum(mined) == 1L) {
      grp <- grp[mined]
    } else {
      txt <- get_txt()
      observed <- vapply(grp, function(g)
        any(vapply(g$to, function(n) stringr::str_detect(txt, name_regex(n)), logical(1))),
        logical(1))
      if (sum(observed) != 1L) return(NULL)
      grp <- grp[observed]
    }
  }
  g <- grp[[1]]
  g[which.max(nchar(g$to))]
}

# === Build per-Region_Year customdt + resolve duplicate `from` keys ===
# Stack mined acronyms (to = long form, from = acronym) over global_dict
# (to = canonical, from = alias), drop duplicates, and resolve any `from`
# that maps to more than one `to` with resolve_dup_from(). All rows use
# match_partial_entity = TRUE (the per-GSP nicknames source that needed
# FALSE in kings is not used here). Every plan-defined alias is kept.
build_customdt_for_ry <- function(ry) {
  files <- ry_member_files(ry)
  acron <- mine_acronyms_for_ry(files)
  if (nrow(acron) > 0L) setnames(acron, c("name", "acronym"), c("to", "from"))
  else acron <- data.table(to = character(0), from = character(0), source = character(0))

  customdt <- rbind(acron[, .(to, from, source)], global_dict, fill = TRUE)
  customdt <- customdt[!is.na(to) & !is.na(from) &
                       nchar(to) > 0 & nchar(from) > 0 & to != from]
  customdt <- unique(customdt, by = c("to", "from"))   # acronyms listed first win

  txt_cache <- NULL
  get_txt <- function() {
    if (is.null(txt_cache)) txt_cache <<- plan_text(files)
    txt_cache
  }
  dups <- customdt[, .N, by = from][N > 1L, from]
  unresolved <- character(0)
  if (length(dups)) {
    resolved <- rbindlist(lapply(dups, function(d) {
      r <- resolve_dup_from(customdt[from == d], get_txt)
      if (is.null(r)) unresolved <<- c(unresolved, d)
      r
    }))
    customdt <- rbind(customdt[!from %in% dups], resolved)
  }
  customdt$match_partial_entity <- TRUE
  attr(customdt, "unresolved") <- unresolved
  customdt
}

# === Apply disambiguation ===
# For each Region_Year: read the extract, snapshot the original entity_name
# as raw_entity_name (crosswalk/debugging), normalize the entity-name columns
# through clean_entities() so they match the customdt surface form, run
# disambiguate(), and save. clean_entities() on both sides closes the
# concatenator-vs-clean_entities punctuation drift before lookups.
results <- vector(mode = "list", length = length(extract_files))
names(results) <- ry_keys

for (m in todo_idx) {
  ry <- ry_keys[m]
  message(sprintf("[%d/%d] %s", match(m, todo_idx), length(todo_idx), ry))
  res <- tryCatch({
    customdt <- build_customdt_for_ry(ry)
    edgenodelist <- readRDS(extract_files[m])

    edgenodelist$nodelist$raw_entity_name <- edgenodelist$nodelist$entity_name
    edgenodelist$edgelist$source      <- clean_entities(edgenodelist$edgelist$source)
    edgenodelist$edgelist$target      <- clean_entities(edgenodelist$edgelist$target)
    edgenodelist$nodelist$entity_name <- clean_entities(edgenodelist$nodelist$entity_name)

    # Alias audit: the resolved map with each row's provenance, whether the
    # alias occurs verbatim as a node, and a bare_alias flag for single
    # capitalized words used as aliases ("Sacramento" -> City_of_Sacramento),
    # which are kept but easy to revisit. Unresolved collisions are listed
    # with to = NA.
    unres <- attr(customdt, "unresolved")
    audit <- rbind(
      customdt[, .(ry = ry, from, to, source,
                   exact_hit = from %in% edgenodelist$nodelist$entity_name,
                   bare_alias = grepl("^[A-Z][a-z]+$", from))],
      data.table(ry = rep(ry, length(unres)), from = unres, to = NA_character_,
                 source = rep("unresolved_collision", length(unres)),
                 exact_hit = unres %in% edgenodelist$nodelist$entity_name,
                 bare_alias = grepl("^[A-Z][a-z]+$", unres)))
    atomic_write(file.path(alias_dir, paste0(ry, ".csv")),
                 function(p) fwrite(audit, p))

    edgenodelist <- disambiguate(
      from                 = as.list(customdt$from),
      to                   = as.list(customdt$to),
      match_partial_entity = customdt$match_partial_entity,
      textnet_extract      = edgenodelist,
      try_drop             = try_drop)

    atomic_saveRDS(edgenodelist, out_paths[m])
    edgenodelist
  }, error = function(e) {
    message(sprintf("  ERROR (%s): %s -- continuing", ry, conditionMessage(e)))
    NULL
  })
  results[[m]] <- res
}

# === Combined list (parity with raw_extracts.RDS) ===
# Read whatever disambiguated extracts now exist on disk so the combined file
# reflects the full corpus, not just this run's to-do subset.
all_out <- file.path(out_dir, paste0("extract_", ry_keys, ".RDS"))
have    <- file.exists(all_out)
combined <- lapply(all_out[have], readRDS)
names(combined) <- ry_keys[have]
saveRDS(combined, "tijuanabox/core_data/disambiguated_extracts.RDS")
message("Done. ", sum(have), " disambiguated extract(s) on disk.")
