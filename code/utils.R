# utils.R — shared helpers for the tijuana network pipeline.
# Sourced by textnet_parse_and_extract.R, disambiguate_nodelists.R,
# build_igraphs.R, and audit_pipeline.R. Keeps the dictionary list and the
# schema-aware loaders in one place so the parse step (entity ruler) and the
# disambiguation step stay in sync, and provides crash-safe atomic writes.
#
# Usage in a script (run from the repo root):
#   source("code/utils.R")
#
# Ported/adapted from the kings core_code pipeline (_config.R, step3, step4).
# Deliberately lightweight: no filekey.csv / env-var config layer — tijuana's
# paths are few and stable, so the KISS choice is plain relative paths in
# each script plus this shared helper file.

suppressPackageStartupMessages({
  library(stringr)
  library(data.table)
})

# Pipeline flags + tunables (CLOBBER, TESTING, TESTING_N, MIN_PAGE_CHARS,
# PARSE_WORKERS, SPACY_ENV) and atomic_write()/atomic_saveRDS() live in
# _config.R, kings-style. Sourcing utils.R brings them in too.
source("code/_config.R")

# === Dictionaries ===========================================================
# Canonical list of curated dictionaries the pipeline knows about. Used by
# the parse step (entity-ruler patterns) AND the disambiguation step
# (alias -> canonical map). Edit here; both steps pick it up.
#
# Schema note: the five water + utility dicts share the `all_names`
# pipe-delimited schema (first piece = canonical, rest = aliases).
# gov_entities_dict has (State, Agency, Abbr) columns instead. Both loaders
# below detect the schema at load time and handle either form.
DICT_DIR  <- "code/dicts"
DICT_KEYS <- c("water_entity_dictionary",
               "water_infrastructure_dictionary",
               "water_bodies_dictionary",
               "water_gsa_dictionary",
               "ca_utilities_dictionary",
               "gov_entities_dict")

# Resolve a dictionary key to its CSV path. Errors loudly if missing so a
# typo in DICT_KEYS surfaces immediately rather than silently dropping a dict.
dict_path <- function(key) {
  p <- file.path(DICT_DIR, paste0(key, ".csv"))
  if (!file.exists(p)) stop("Dictionary not found: ", p,
                            " (check DICT_DIR / DICT_KEYS in code/utils.R)")
  p
}

# Extract the Region_Year grouping key (e.g. "Region_7_2020") from a path or
# filename. The unit of analysis in tijuana is Region_Year: individual PDFs
# (clean parquet, raw-pages parquet) carry it as a filename prefix
# (Region_X_YYYY_<rest>), and per-Region_Year extracts are named
# extract_<Region_Year>.RDS. Legacy double-underscore (Region_X__YYYY) is
# normalized to a single underscore. Returns NA if no key is present.
region_year_key <- function(x) {
  b <- basename(x)
  b <- stringr::str_replace(b, "(Region_[^_]+)__([0-9]{4})", "\\1_\\2")
  stringr::str_extract(b, "Region_[^_]+_[0-9]{4}")
}

# TESTING subset helper. When TESTING is on (from _config.R), restrict a vector
# of file paths to those belonging to the first TESTING_N Region_Years (sorted),
# so a --testing run is a coherent end-to-end smoke test on a few complete
# Region_Year networks. No-op when TESTING is off. Every R step funnels its
# input file list through this so the subset is identical across steps.
testing_filter <- function(paths) {
  if (!isTRUE(TESTING)) return(paths)
  ry   <- region_year_key(paths)
  keep <- head(sort(unique(ry[!is.na(ry)])), TESTING_N)
  message("TESTING: restricting to ", length(keep), " Region_Year(s): ",
          paste(keep, collapse = ", "))
  paths[!is.na(ry) & ry %in% keep]
}

# Normalize a dict surface form to the spaCy concatenated entity surface
# (hyphens and whitespace -> underscore) so dict aliases align with the
# nodelist's concatenated entity names. Idempotent.
to_concat <- function(x) stringr::str_replace_all(x, "-|\\s", "_")

# --- Entity-ruler loader (parse step) -------------------------------------
# Returns a flat character vector of every candidate entity surface in a
# dictionary (canonical + all aliases), space-separated so the entity ruler
# matches raw PDF text; the parse step filters to multi-word terms
# afterwards.
load_dict_terms <- function(f) {
  if (!file.exists(f)) { warning("Missing dictionary: ", f); return(character(0)) }
  d <- read.csv(f, stringsAsFactors = FALSE)
  if ("all_names" %in% names(d)) {
    unlist(strsplit(d$all_names, split = "|", fixed = TRUE))
  } else if (all(c("Agency", "Abbr") %in% names(d))) {
    unique(c(d$Agency, d$Abbr))
  } else {
    warning("Unknown dictionary schema (", f,
            "): expected 'all_names' or Agency+Abbr")
    character(0)
  }
}

# --- Disambiguation loader (disambiguate step) ----------------------------
# Returns a (to, from) data.table of alias -> canonical pairs. A dictionary
# row only contributes if it links an alias to a *different* canonical;
# single-name rows (no alias) and self-mappings tell disambiguate() nothing
# and are filtered out by the caller. Names are concatenated and run through
# textNet::clean_entities() so they meet the nodelist in the same surface form.
load_alias_pairs <- function(f) {
  if (!file.exists(f)) { warning("Missing dictionary: ", f); return(NULL) }
  d <- read.csv(f, stringsAsFactors = FALSE)
  if ("all_names" %in% names(d)) {
    data.table::rbindlist(lapply(d$all_names, function(s) {
      parts <- strsplit(s, "|", fixed = TRUE)[[1]]
      if (length(parts) < 2L) return(NULL)   # canonical only, no alias
      canonical <- textNet::clean_entities(to_concat(parts[1]),  remove_nums = TRUE)
      aliases   <- textNet::clean_entities(to_concat(parts[-1]), remove_nums = TRUE)
      data.table::data.table(to = canonical, from = aliases)
    }))
  } else if (all(c("Agency", "Abbr") %in% names(d))) {
    canonical <- textNet::clean_entities(to_concat(d$Agency), remove_nums = TRUE)
    aliases   <- textNet::clean_entities(to_concat(d$Abbr),   remove_nums = TRUE)
    data.table::data.table(to = canonical, from = aliases)
  } else {
    warning("Unknown dictionary schema (", f,
            "): expected 'all_names' or Agency+Abbr")
    NULL
  }
}

# Build the full alias->canonical map from every dictionary in DICT_KEYS,
# dropping NA / empty / self-mapping rows. This is the `global_dict` the
# disambiguation step stacks under each Region_Year's mined acronyms.
#
# Returns (to, from, source) where source = "dict:<key>" (first dictionary
# listing the pair). Aliases that are MORE specific than their canonical by a
# direction word ("Upper Sacramento River" -> "Sacramento River") are dropped:
# they name a different (sub)feature, and folding them is a false merge.
# Acronyms whose expansion carries the direction word (EBMUD) are unaffected.
build_global_dict <- function(keys = DICT_KEYS) {
  csvs <- vapply(keys, dict_path, character(1))
  gd   <- data.table::rbindlist(lapply(seq_along(csvs), function(i) {
    p <- load_alias_pairs(csvs[i])
    if (!is.null(p) && nrow(p)) p[, source := paste0("dict:", keys[i])]
    p
  }))
  gd <- gd[!is.na(to) & !is.na(from) & nchar(to) > 0 & nchar(from) > 0 &
           to != from]
  gd <- unique(gd, by = c("to", "from"))
  extra_dir <- mapply(function(f, t) {
    grepl("_", f, fixed = TRUE) &&   # spelled-out alias, not an acronym (MID)
    length(setdiff(intersect(name_tokens(normalize_name_key(f))[[1]], DIRECTION_TOKENS),
                   name_tokens(normalize_name_key(t))[[1]])) > 0L
  }, gd$from, gd$to)
  if (any(extra_dir)) {
    message("  build_global_dict: dropped ", sum(extra_dir),
            " direction-qualified alias(es), e.g. ",
            paste(head(paste(gd$from[extra_dir], "->", gd$to[extra_dir]), 3),
                  collapse = "; "))
  }
  gd <- gd[!extra_dir]
  # GSA member-agency aliases (kings GSP context): the GSA dictionary lists
  # an agency's own name as an alias of its GSA ("County of Monterey" ->
  # "County of Monterey GSA"). In IRWM plans that would rewrite the agency
  # itself into its GSA role, a false merge, so these are dropped.
  is_gsa_member <- is_gsa_member_alias(gd$from, gd$to)
  if (any(is_gsa_member)) {
    message("  build_global_dict: dropped ", sum(is_gsa_member),
            " GSA member-agency alias(es), e.g. ",
            paste(head(paste(gd$from[is_gsa_member], "->", gd$to[is_gsa_member]), 2),
                  collapse = "; "))
  }
  gd[!is_gsa_member]
}

# TRUE where `to` is `from` plus a trailing GSA designation.
is_gsa_member_alias <- function(from, to) {
  kf <- normalize_name_key(from); kt <- normalize_name_key(to)
  grepl("_(gsa|groundwater_sustainability_agency)$", kt) & startsWith(kt, paste0(kf, "_"))
}

# --- Entity-ruler labels (parse step) -------------------------------------
# The ruler labels each term with a standard spaCy entity type, so ruler
# matches sit alongside spaCy's own entities instead of under a catch-all
# label. Each dictionary has a default label; a few row types override it.
DICT_SPACY_LABELS <- c(water_entity_dictionary         = "ORG",
                       water_infrastructure_dictionary = "FAC",
                       water_bodies_dictionary         = "LOC",
                       water_gsa_dictionary            = "ORG",
                       ca_utilities_dictionary         = "ORG",
                       gov_entities_dict               = "ORG")
DICT_TYPE_SPACY_LABELS <- c(statute = "LAW", publication = "WORK_OF_ART")
.DICT_TYPE_COLS <- c("entity_type", "body_type", "infra_type")

# Returns a (term, label, is_canonical) data.table for every name in one
# dictionary. Terms keep their on-disk surface form, the same strings
# load_dict_terms() returns, so the two can be joined.
load_dict_labels <- function(f, key) {
  if (!file.exists(f)) { warning("Missing dictionary: ", f); return(NULL) }
  d <- read.csv(f, stringsAsFactors = FALSE)
  if ("all_names" %in% names(d)) {
    tcol  <- intersect(.DICT_TYPE_COLS, names(d))[1]
    parts <- strsplit(d$all_names, "|", fixed = TRUE)
    type  <- if (is.na(tcol)) NA_character_ else rep(d[[tcol]], lengths(parts))
    dt <- data.table::data.table(
      term         = unlist(parts),
      type         = type,
      is_canonical = unlist(lapply(parts, function(p) seq_along(p) == 1L)))
  } else if (all(c("Agency", "Abbr") %in% names(d))) {
    # No type column; the gov dict also lists statutes (SGMA, CEQA, NEPA),
    # so a name whose last word marks a law is a statute, abbreviation too.
    agency <- d$Agency
    type   <- ifelse(head_word_labels(agency) %in% "LAW", "statute", NA_character_)
    dt <- data.table::data.table(
      term         = c(agency, d$Abbr),
      type         = c(type, type),
      is_canonical = rep(c(TRUE, FALSE), each = nrow(d)))
  } else {
    warning("Unknown dictionary schema (", f,
            "): expected 'all_names' or Agency+Abbr")
    return(NULL)
  }
  dt[, term := stringr::str_squish(term)]
  dt[, label := data.table::fcoalesce(unname(DICT_TYPE_SPACY_LABELS[type]),
                                      unname(DICT_SPACY_LABELS[key]))]
  dt[!is.na(term) & nzchar(term), .(term, label, is_canonical)]
}

# Term -> label for every dictionary term. A term listed in several rows or
# dictionaries keeps one label: a row where it is the canonical name beats
# one where it is an alias, then DICT_KEYS order wins (specific water dicts
# before the broad gov dict).
build_dict_labels <- function(keys = DICT_KEYS) {
  dt <- data.table::rbindlist(lapply(keys, function(k)
    load_dict_labels(dict_path(k), key = k)[, key_rank := match(k, keys)]))
  data.table::setorder(dt, term, -is_canonical, key_rank)
  unique(dt, by = "term")[, .(term, label)]
}

# Labels for ruler terms with no dictionary entry (doc-mined acronym
# expansions, regional JSON dicts), guessed from the term's last word:
# "... Water District" -> ORG, "... Act" -> LAW, "... Creek" -> LOC.
# Returns NA when the last word is not listed; the parse step leaves those
# terms out of the ruler so spaCy labels them itself.
HEAD_WORD_SPACY_LABELS <- list(
  ORG = c("district", "districts", "agency", "agencies", "authority",
          "association", "council", "councils", "committee", "commission",
          "company", "corporation", "institute", "board", "department",
          "administration", "service", "services", "alliance", "coalition",
          "group", "laboratory", "center", "foundation", "partnership",
          "conservancy", "cooperative", "utility", "bureau", "office",
          "division", "governments", "society", "university", "college",
          "trust", "consortium", "collaborative", "corps", "inc", "llc",
          "associates", "subcommittee"),
  GPE = c("county", "city", "town"),
  LOC = c("river", "creek", "lake", "basin", "subbasin", "valley", "delta",
          "bay", "watershed", "slough", "estuary", "aquifer", "marsh",
          "park", "refuge", "forest", "canyon"),
  FAC = c("dam", "canal", "aqueduct", "pipeline", "plant", "reservoir",
          "facility", "tunnel", "levee", "weir", "bypass"),
  LAW = c("act", "code", "bill", "ordinance", "regulations", "proposition"),
  WORK_OF_ART = c("plan", "study", "report", "assessment", "handbook",
                  "bulletin", "manual", "guidelines", "strategy"))

head_word_labels <- function(terms) {
  lookup <- stats::setNames(rep(names(HEAD_WORD_SPACY_LABELS),
                                lengths(HEAD_WORD_SPACY_LABELS)),
                            unlist(HEAD_WORD_SPACY_LABELS))
  # In "X of Y" the head is the last word of X ("Corporation of Mariposa
  # County" is an ORG, not a GPE).
  head <- sub("\\s+(of|for)\\s.*$", "", terms, ignore.case = TRUE)
  unname(lookup[tolower(stringr::word(head, -1))])
}

# === Proper-noun filter (entity-ruler terms) ================================
# The ruler should only impose proper nouns. Acronym glossaries also expand
# common concepts ("SLR" -> "sea level rise", "BMP" -> "Best Management
# Practices"), and glossaries title-case those, so casing in the glossary
# alone can't separate them from names. The corpus can: a proper noun is
# (almost) never written in lowercase in running text, while a concept is.
#
# A term is kept only if
#   1. every content word starts with a capital or contains a digit
#      (function words like "of", "and", "de" are exempt), and
#   2. among its corpus occurrences (case-insensitive), the share written
#      entirely in lowercase is <= max_lower_share. Terms seen fewer than
#      min_count times pass on rule 1 alone (too rare to judge).
# Returns a data.table (term, n, n_lower, lower_share, keep) so callers can
# both filter and log what was dropped.
.FUNCTION_WORDS <- c("of", "and", "the", "for", "in", "on", "to", "at", "by",
                     "with", "&", "a", "an", "de", "del", "la", "las", "los",
                     "el", "y")

proper_noun_terms <- function(terms, text_list, max_lower_share = 0.1,
                              min_count = 3L) {
  norm <- function(x) {
    x <- stringi::stri_replace_all_regex(x, "['\u2019]", "")  # Governor's -> Governors
    stringi::stri_trim_both(stringi::stri_replace_all_regex(x, "[^\\p{L}\\p{N}&]+", " "))
  }
  # URLs/emails are lowercase by convention (noaa.gov) and would count as
  # common-noun usage, so they are removed from the corpus before counting.
  strip_urls <- function(x) stringi::stri_replace_all_regex(
    x, "\\S*(https?://|www\\.|@)\\S*|\\S+\\.(gov|org|com|edu|net|us)\\b\\S*", " ",
    opts_regex = stringi::stri_opts_regex(case_insensitive = TRUE))
  terms <- unique(terms)
  words <- strsplit(norm(terms), " ", fixed = TRUE)
  capitalized <- vapply(words, function(w) {
    w <- w[!tolower(w) %in% .FUNCTION_WORDS]
    length(w) > 0L && all(grepl("^[[:upper:]]|[[:digit:]]", w))
  }, logical(1))

  # Count occurrences by tokenizing the corpus once and matching k-grams that
  # start at a term's first word (a per-term substring scan over a ~200M-char
  # corpus is far too slow). Occurrences directly after a capitalized word are
  # skipped: they sit inside a longer name ("Vista Irrigation District") and
  # would make a generic term ("Irrigation District") look like a proper noun.
  tok    <- stringi::stri_split_regex(norm(strip_urls(unlist(text_list))), " +")
  tok    <- unlist(tok, use.names = FALSE)
  tok_lc <- tolower(tok)
  N      <- length(tok)
  key    <- tolower(norm(terms))
  klen   <- lengths(strsplit(key, " ", fixed = TRUE))
  n <- n_lower <- integer(length(terms))
  for (k in unique(klen)) {
    idx   <- which(klen == k)
    first <- vapply(strsplit(key[idx], " ", fixed = TRUE), `[`, "", 1L)
    pos   <- which(tok_lc %in% first)
    pos   <- pos[pos + k - 1L <= N]
    prev  <- tok[pmax(pos - 1L, 1L)]
    pos   <- pos[pos == 1L | !grepl("^[[:upper:]]", prev) |
                 tolower(prev) %in% .FUNCTION_WORDS]
    gram  <- do.call(paste, lapply(seq_len(k) - 1L, function(j) tok_lc[pos + j]))
    orig  <- do.call(paste, lapply(seq_len(k) - 1L, function(j) tok[pos + j]))
    m     <- match(gram, key[idx])
    hit   <- !is.na(m)
    n[idx]       <- tabulate(m[hit], nbins = length(idx))
    n_lower[idx] <- tabulate(m[hit & orig == gram], nbins = length(idx))
  }
  share <- ifelse(n > 0, n_lower / n, 0)

  data.table::data.table(
    term = terms, n = n, n_lower = n_lower, lower_share = round(share, 3),
    keep = capitalized & (n < min_count | share <= max_lower_share))
}

# === Acronym mining =========================================================
# One deterministic acronym miner used by BOTH the parse step (its `name`
# column enriches the entity ruler) and the disambiguation step (its
# (name, acronym) pairs become alias->canonical rows). This replaces the
# Claude-API region-dictionary process for the common case of tabular
# glossaries + in-text parenthetical definitions.
#
#   rawpg_files : raw-pages parquets (newline-preserved) -> front-matter
#                 acronym tables via extract_front_matter_acronyms()
#   clean_files : cleaned-text parquets -> parenthetical "Long Form (ACR)"
#                 definitions via find_intext_acronyms()
#
# Returns a unique (name, acronym) data.table. `name` is the full expansion
# in spaCy concatenated form (underscores), run through clean_entities() so
# it meets the nodelist surface in the disambiguation step. Front-matter rows
# win over in-text on an acronym collision (a document's own glossary is most
# authoritative). Requires textNet + arrow available (loaded by the callers).
#
# The miner is split into three composable pieces so a caller that already has
# the cleaned text in memory (the parse step) can mine in-text acronyms without
# re-reading the parquets:
#   mine_frontmatter_acronyms(rawpg_files) : reads raw-pages parquets
#   mine_intext_acronyms(text_list)        : operates on already-loaded text
#   combine_acronyms(fm, il)               : dedupe + clean (front-matter wins)
# mine_acronyms(clean_files, rawpg_files) is the file-based convenience wrapper
# (used by the disambiguation step).
.empty_acronyms <- function() data.table::data.table(name = character(0),
                                                     acronym = character(0))

mine_frontmatter_acronyms <- function(rawpg_files = character(0)) {
  data.table::rbindlist(lapply(rawpg_files, function(f) {
    tp <- arrow::read_parquet(f)$raw_text
    tp <- tp[!is.na(tp) & nchar(tp) > 0]
    if (length(tp) == 0L) return(.empty_acronyms())
    out <- tryCatch(textNet::extract_front_matter_acronyms(tp),
                    error = function(e) {
                      warning("extract_front_matter_acronyms failed for ", f,
                              ": ", conditionMessage(e)); .empty_acronyms() })
    if (is.null(out) || nrow(out) == 0L) .empty_acronyms() else out
  }), fill = TRUE)
}

# text_list: a list (or vector) of character vectors of page text. Newlines are
# collapsed here, so callers may pass either raw or already-collapsed text.
mine_intext_acronyms <- function(text_list) {
  if (is.character(text_list)) text_list <- list(text_list)
  data.table::rbindlist(lapply(text_list, function(txt) {
    txt <- stringr::str_replace_all(txt, "\\n", " ")
    txt <- txt[!is.na(txt) & nchar(txt) > 0]
    if (length(txt) == 0L) return(.empty_acronyms())
    out <- tryCatch(textNet::find_intext_acronyms(txt),
                    error = function(e) {
                      warning("find_intext_acronyms failed: ",
                              conditionMessage(e)); .empty_acronyms() })
    if (is.null(out) || nrow(out) == 0L) .empty_acronyms() else out
  }), fill = TRUE)
}

combine_acronyms <- function(fm, il) {
  if (nrow(fm) == 0L && nrow(il) == 0L) return(.empty_acronyms())
  mined <- unique(rbind(fm, il, fill = TRUE), by = "acronym")  # front-matter wins
  mined$name    <- textNet::clean_entities(mined$name)
  mined$acronym <- textNet::clean_entities(mined$acronym)
  mined <- unique(mined, by = "acronym")
  mined[nchar(name) > 0 & nchar(acronym) > 0]
}

mine_acronyms <- function(clean_files = character(0), rawpg_files = character(0)) {
  fm <- mine_frontmatter_acronyms(rawpg_files)
  il <- mine_intext_acronyms(lapply(clean_files, function(f) arrow::read_parquet(f)$text))
  combine_acronyms(fm, il)
}

# === Entity matching (crosswalk step 04b) ====================================
# Building blocks for nominal entity matching. The ground rules:
#   1. precision over recall: an unmerged duplicate beats a false merge;
#   2. nominal evidence only: two names are matched because their *strings*
#      say they are the same (spelling, format, word order, elaboration),
#      never because of outside knowledge that differently named things are
#      the same entity.
# Names here are the post-step-04 entity names (lowercase, "_"-concatenated).

# Tokens that name no particular entity on their own ("the project", "the
# region", "participating agencies"). A name made only of these is generic.
GENERIC_TOKENS <- c(
  # heads
  "project", "projects", "plan", "plans", "program", "programs", "region",
  "regions", "county", "counties", "state", "states", "district", "districts",
  "city", "cities", "town", "towns", "board", "boards", "agency", "agencies",
  "authority", "authorities", "commission", "commissions", "council",
  "councils", "committee", "committees", "department", "departments",
  "group", "groups", "rwmg", "rwmgs", "irwm", "irwmp", "irwmps", "tribe",
  "tribes", "partner", "partners", "stakeholder", "stakeholders", "member",
  "members", "entity", "entities", "organization", "organizations",
  "government", "governments", "community", "communities", "public", "staff",
  "applicant", "applicants", "sponsor", "sponsors", "proponent", "proponents",
  "consultant", "consultants", "utility", "utilities", "area", "areas",
  "we", "us", "our", "they", "it", "partnership", "partnerships",
  # modifiers
  "regional", "local", "participating", "lead", "managing", "implementing",
  "responsible", "other", "all", "various", "each", "such", "said", "this",
  "these", "those", "its", "their", "integrated", "water", "management",
  "planning", "federal", "municipal", "special", "nonprofit", "non", "profit",
  "tribal", "appropriate",
  # common nouns that pick out no particular body ("area of interest",
  # "interested parties", "water supplier", "health officer")
  "interest", "interests", "interested", "party", "parties", "supplier",
  "suppliers", "worksheet", "worksheets", "officer", "officers", "designated")

# A name that opens with an indefinite article or quantifier is a common-noun
# phrase in the plan's own text ("an Area of Interest", "a Designated
# Committee", "an IRWMP update"), so it is generic whatever follows.
INDEFINITE_LEADS <- c("a", "an", "another", "any", "some", "every", "each")

# Words that describe what kind of body something is but do not identify
# which one. A name is "distinctive" (eligible for cross-region linking) only
# if it has a token outside this set (see is_distinctive_token()).
ROLE_TOKENS <- unique(c(GENERIC_TOKENS,
  "california", "united", "national", "american", "resources", "resource",
  "quality", "control", "conservation", "flood", "sanitation", "sanitary",
  "irrigation", "groundwater", "sustainability", "sustainable", "advisory",
  "technical", "steering", "executive", "association", "associations",
  "joint", "powers", "service", "services", "works", "division", "office",
  "bureau", "environmental", "protection", "health", "conservancy",
  "foundation", "coalition", "alliance", "institute", "center", "university",
  "college", "company", "corporation", "inc", "llc", "river", "creek",
  "basin", "subbasin", "watershed", "valley", "lake", "bay", "fish",
  "wildlife", "forest", "parks", "park", "recreation", "transportation",
  "engineers", "army", "corps", "reclamation", "geological", "survey",
  "mutual", "wastewater", "stormwater", "recycled", "supply", "storage",
  "development", "trust", "fund", "act", "code", "section", "chapter",
  "article", "paragraph", "appendix", "table", "figure", "volume",
  "proposition", "bill", "senate", "assembly", "order", "permit", "report",
  "study", "assessment", "policy", "regulation", "regulations"))

# Direction / qualifier words. Two names that differ in these name different
# things ("Upper X" vs "X", "North X" vs "South X").
DIRECTION_TOKENS <- c("north", "south", "east", "west", "northern", "southern",
                      "eastern", "western", "upper", "lower", "central",
                      "greater", "new", "old", "middle", "mid", "northeast",
                      "northwest", "southeast", "southwest", "inner", "outer")

# Statewide laws whose bare names are unambiguous across regions.
STATEWIDE_LAW_RE <- "^(proposition|prop|senate_bill|assembly_bill|sb|ab)_[0-9]+[a-z]?$"

# spaCy type -> matching family. Names in different families never match
# (an organization is not a place: "american_river_basin" ORG vs LOC).
TYPE_FAMILY <- c(ORG = "ORG", GPE = "ORG", FAC = "PLACE", LOC = "PLACE",
                 LAW = "LAW")

.MATCH_FUNCTION_WORDS <- c("of", "and", "the", "for", "in", "on", "to", "at",
                           "by", "with", "a", "an")
.SAFE_ABBREV <- c(dept = "department", dist = "district", assn = "association",
                  assoc = "association", intl = "international",
                  natl = "national", govt = "government")

name_tokens <- function(x) {
  lapply(strsplit(x, "_", fixed = TRUE), function(t) t[nzchar(t)])
}

# Merge key (normalization ladder N0-N2). Two names with the same key are the
# same name up to case, punctuation, a possessive or initialism "s"
# ("clark_s_peak" = "clarks_peak", "u_s_army" = "us_army"), a leading "the",
# dangling trailing function words ("propositions_84_and"), "&" vs "and" and
# a few unambiguous abbreviations. Word order and plurals are NOT folded.
normalize_name_key <- function(x) {
  x <- tolower(x)
  x <- gsub("&", "_and_", x, fixed = TRUE)
  x <- gsub("[^a-z0-9]+", "_", x)
  vapply(name_tokens(x), function(t) {
    if (length(t) == 0L) return("")
    # possessive / initialism "s": glue onto the previous token
    s_pos <- which(t == "s")
    s_pos <- s_pos[s_pos > 1L]
    for (i in rev(s_pos)) { t[i - 1L] <- paste0(t[i - 1L], "s"); t <- t[-i] }
    hit <- t %in% names(.SAFE_ABBREV)
    t[hit] <- .SAFE_ABBREV[t[hit]]
    while (length(t) > 1L && t[1] == "the") t <- t[-1]
    while (length(t) > 1L && t[length(t)] %in% .MATCH_FUNCTION_WORDS)
      t <- t[-length(t)]
    paste(t, collapse = "_")
  }, character(1), USE.NAMES = FALSE)
}

# Identifier tokens: anything with a digit, roman numerals, single letters.
# Names that differ in these are different things (section_2422 / 2642,
# state_highway_4 / 43, appendix_a / appendix_b, volume_ii / volume_iii).
is_id_token <- function(t) {
  grepl("[0-9]", t) | nchar(t) == 1L |
    grepl("^(i|ii|iii|iv|v|vi|vii|viii|ix|x|xi|xii)$", t)
}

# Returns NA when a pair may be matched, otherwise the reason it may not.
# ta, tb: token vectors (from the merge key); fa, fb: type families.
hard_block <- function(ta, tb, fa = NA, fb = NA) {
  ida <- sort(ta[is_id_token(ta)]); idb <- sort(tb[is_id_token(tb)])
  if (!identical(ida, idb)) return("id_token")
  if (!setequal(intersect(ta, DIRECTION_TOKENS), intersect(tb, DIRECTION_TOKENS)))
    return("direction")
  if (!is.na(fa) && !is.na(fb) && fa != fb) return("type_family")
  NA_character_
}

# A name is generic when it opens with an indefinite article (see
# INDEFINITE_LEADS; a following single letter is an initial, "a_j_smith", and
# does not count), or when every content token is in GENERIC_TOKENS and it
# has no identifier token. Dictionary surfaces ("state_water_board") are never
# generic: the caller passes them in `dict_keys`.
is_generic_name <- function(keys, dict_keys = character(0)) {
  vapply(seq_along(keys), function(i) {
    t <- name_tokens(keys[i])[[1]]
    if (keys[i] %in% dict_keys) return(FALSE)
    if (length(t) > 1L && t[1] %in% INDEFINITE_LEADS && nchar(t[2]) > 1L)
      return(TRUE)
    t <- t[!t %in% .MATCH_FUNCTION_WORDS]
    length(t) > 0L && !any(is_id_token(t)) && all(t %in% GENERIC_TOKENS) &&
      !keys[i] %in% dict_keys
  }, logical(1))
}

# Word knowledge used by the typo rule and the distinctiveness test.
#   common : lowercase English words (kings eng_words.rda, lowercase entries)
#   known  : common words + proper nouns in eng_words + place/name tokens
#            from the curated dictionaries
# hunspell, if installed, is consulted for words outside both lists.
load_word_knowledge <- function(dict_tokens = character(0)) {
  e <- new.env()
  load(file.path(DICT_DIR, "eng_words.rda"), envir = e)
  w <- get("eng_words", envir = e)
  w <- w[validUTF8(w)]
  w <- w[!grepl("'", w, fixed = TRUE)]
  common <- unique(w[w == tolower(w)])
  place  <- setdiff(unique(dict_tokens), c(ROLE_TOKENS, .MATCH_FUNCTION_WORDS))
  place  <- place[nchar(place) >= 3L & !grepl("[0-9]", place)]
  list(common = common,
       known  = unique(c(common, tolower(w), place)),
       place  = place,
       has_hunspell = requireNamespace("hunspell", quietly = TRUE))
}

is_known_word <- function(t, wk) {
  k <- t %in% wk$known
  if (wk$has_hunspell && any(!k)) k[!k] <- hunspell::hunspell_check(t[!k])
  k
}

# A token identifies a particular entity: not a role/generic/function/
# direction word, not an identifier, at least 3 letters, and either not a
# common English word or a known place/name token ("orange", "kings").
is_distinctive_token <- function(t, wk) {
  !t %in% c(ROLE_TOKENS, .MATCH_FUNCTION_WORDS, DIRECTION_TOKENS) &
    !is_id_token(t) & nchar(t) >= 3L &
    (!t %in% wk$common | t %in% wk$place)
}

# High-confidence typo: same token count, exactly one token differs, by a
# small edit distance; the rare spelling is not a known word while the
# common one is; and the rare spelling is used less often. Catches
# "state_water_resouces_control_board"; leaves "city_of_eureka" /
# "city_of_yreka" alone (both are known place names).
# ta, tb: token vectors; na, nb: corpus appearances of each name.
typo_side <- function(ta, tb, na, nb, wk) {
  if (length(ta) != length(tb)) return(NA_character_)
  d <- which(ta != tb)
  if (length(d) != 1L) return(NA_character_)
  x <- ta[d]; y <- tb[d]
  if (min(nchar(x), nchar(y)) < 4L || is_id_token(x) || is_id_token(y))
    return(NA_character_)
  lev <- utils::adist(x, y)[1, 1]
  if (lev > if (min(nchar(x), nchar(y)) < 7L) 1L else 2L) return(NA_character_)
  # a difference confined to the final letter is a suffix (sierran /
  # sierras), not a typo
  if (nchar(x) == nchar(y) && substr(x, 1, nchar(x) - 1L) == substr(y, 1, nchar(y) - 1L))
    return(NA_character_)
  # ...as is one extra final letter (sierra / sierran)
  if (startsWith(x, y) || startsWith(y, x)) return(NA_character_)
  # acronyms (no vowel) are not spell-checkable (fcwcd / fwwcd)
  if (!grepl("[aeiouy]", x) || !grepl("[aeiouy]", y)) return(NA_character_)
  kx <- is_known_word(x, wk); ky <- is_known_word(y, wk)
  if (kx == ky) return(NA_character_)
  # the unknown spelling must be the rarer one
  if (!kx && na < nb) return("a")   # a is the typo
  if (!ky && nb < na) return("b")
  NA_character_
}

# Subunit test: is `child` the full `parent` name plus an organizational-unit
# suffix ("yolo_county_public_works" + "advisory_board"), or a unit "of" the
# parent ("board_of_directors_of_<parent>")? Subunits become parent links,
# never merges.
.UNIT_MODIFIERS <- c("technical", "advisory", "steering", "executive",
                     "coordinating", "citizens", "stakeholder", "policy",
                     "management", "oversight", "planning", "finance",
                     "governing", "public", "works", "engineering",
                     "operations", "environmental", "health")
.UNIT_HEADS <- c("board", "board_of_directors", "board_of_supervisors",
                 "committee", "subcommittee", "division", "department",
                 "council", "workgroup", "working_group",
                 "task_force", "commission")
is_subunit_extra <- function(extra) {
  e <- paste(extra, collapse = "_")
  heads <- paste(.UNIT_HEADS, collapse = "|")
  mods  <- paste(.UNIT_MODIFIERS, collapse = "|")
  grepl(paste0("^((", mods, ")_)*(", heads, ")$"), e) ||
    grepl("^(department|division|office|bureau)_of_[a-z_]+$", e)
}
subunit_of_prefix_re <- function() {
  paste0("^(board_of_directors|board_of_supervisors|governing_board|",
         "board|advisory_committee|technical_advisory_committee|",
         "steering_committee)_of_(the_)?")
}

# === Atomic writes ==========================================================
# atomic_write() / atomic_saveRDS() are defined in code/_config.R (sourced
# at the top of this file).
