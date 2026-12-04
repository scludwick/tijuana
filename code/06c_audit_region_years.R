# 06c_audit_region_years.R
# Deep node audit of selected Region_Years. Companion to 06b_audit_nodes.Rmd
# (which audits the whole corpus with rule-based flags): this script follows
# every entity through the pipeline for a few Region_Years and shows
#   1. messy nodes in the final graph (06b-style flags + degree),
#   2. raw -> disambiguated rewrites that look wrong (glued tokens, repeated
#      expansions, GSA suffixes, replaced-by-different-words, over-merged groups),
#   3. acronyms left unexpanded and WHY (dictionary conflict dropped by
#      resolve_dup_from(), dictionary alias never applied, no expansion known),
#   4. acronyms expanded inconsistently (same token resolved in some nodes and
#      not in others),
#   5. what step 05 removes (NA endpoints, <2-letter names, isolates),
#   6. the per-Region_Year alias table (mined + dictionary) and the outcome of
#      every alias conflict, when arrow is available to mine acronyms.
#
# Usage (repo root or code/):
#   Rscript code/06c_audit_region_years.R Region_27_2013 Region_01_2018
#   or, interactively:  AUDIT_RYS <- c("Region_27_2013"); source("code/06c_audit_region_years.R")
# Outputs: output/audit/region_years/<Region_Year>/*.csv

suppressPackageStartupMessages({
  library(data.table); library(stringr); library(stringi)
  library(igraph); library(textNet)
})

if (basename(normalizePath(getwd())) == "code") setwd(dirname(normalizePath(getwd())))
suppressMessages(source("code/utils.R"))
disambiguate_safe <- make_disambiguate_safe()

args <- commandArgs(trailingOnly = TRUE)
RYS <- if (exists("AUDIT_RYS")) AUDIT_RYS else if (length(args)) args else
  c("Region_27_2013", "Region_01_2018")

raw_dir       <- "tijuanabox/core_data/raw_extracted_networks"
dis_dir       <- "tijuanabox/core_data/disambiguated_extracted_networks"
uni_dir       <- "tijuanabox/core_data/igraph_objects/uniplex"
clean_dir     <- "tijuanabox/core_data/plan_txts_clean"
raw_pages_dir <- "tijuanabox/core_data/plan_txts_raw_pages"
out_root      <- "output/audit/region_years"

# arrow is only needed to mine acronyms from the parquets. If it cannot load
# (e.g. a missing libssl in an IDE session) the alias-conflict section falls
# back to the dictionaries alone and says so in the summary.
HAVE_ARROW <- tryCatch({ suppressPackageStartupMessages(library(arrow)); TRUE },
                       error = function(e) FALSE)

STOP_WORDS <- c("the", "a", "an", "and", "of", "in", "for", "to", "from", "by",
                "on", "at", "or", "with", "as", "is", "that", "this")
REF_PREFIX <- "^(figure|table|page|appendix|chapter|section|exhibit|attachment)_"
GENERIC    <- c("california", "region", "state", "district", "county", "city",
                "plan", "project", "authority", "agency", "basin", "watershed",
                "valley", "river", "lake", "delta", "federal", "tribal",
                "tribes", "subregion", "workgroup", "watermaster", "program",
                "board", "committee", "department", "management", "water")
KEEP_ACCENTS <- "\u00e1\u00e9\u00ed\u00f3\u00fa\u00fc\u00f1\u0161\u00c1\u00c9\u00cd\u00d3\u00da\u00dc\u00d1\u0160"
BAD_CHAR_RE  <- paste0("[^a-z0-9_", KEEP_ACCENTS, "]")

tokz  <- function(x) strsplit(x, "_", fixed = TRUE)
norm  <- function(x) ifelse(is.na(x), NA_character_, tolower(clean_entities(x)))
is_acr <- function(tk) grepl("^[A-Z][A-Z0-9]{1,7}$", tk)

# ---- helpers --------------------------------------------------------------

# raw name -> final name, from (a) the disambiguated nodelist's raw_entity_name
# and (b) row-aligned raw/disambiguated edgelists (doc_sent_verb is the row
# key), which also covers raw names that were merged into another node.
build_crosswalk <- function(raw, dis) {
  uniq_key <- function(e) e[!(duplicated(doc_sent_verb) |
                              duplicated(doc_sent_verb, fromLast = TRUE))]
  re <- uniq_key(as.data.table(raw$edgelist)[, .(doc_sent_verb, r_src = source, r_tgt = target)])
  de <- uniq_key(as.data.table(dis$edgelist)[, .(doc_sent_verb, d_src = source, d_tgt = target)])
  j  <- merge(re, de, by = "doc_sent_verb")
  from_edges <- rbind(j[, .(raw = r_src, final = d_src)],
                      j[, .(raw = r_tgt, final = d_tgt)])
  from_nodes <- as.data.table(dis$nodelist)[, .(raw = raw_entity_name, final = entity_name)]
  cw <- unique(rbind(from_edges, from_nodes)[!is.na(raw) & !is.na(final)])
  cw[, n_final := uniqueN(final), by = raw]
  cw
}

has_repeat <- function(name) vapply(tokz(name), function(t) {
  n <- length(t)
  for (k in 1:3) {
    if (n < 2 * k) break
    for (i in seq_len(n - 2 * k + 1)) {
      a <- t[i:(i + k - 1)]; b <- t[(i + k):(i + 2 * k - 1)]
      if (identical(a, b) && sum(nchar(a)) >= 3) return(TRUE)
    }
  }
  FALSE
}, logical(1))

# Same idea as 06b: a final token that is "<known word> + tail of a raw token"
# and is not itself a word seen anywhere pre-disambiguation.
detect_glue <- function(final, raw, vocab, raw_vocab) {
  nt <- tokz(final)[[1]]
  rt <- tokz(raw)[[1]]
  rt <- rt[grepl("^[A-Za-z]{3,8}$", rt)]
  cand <- nt[nchar(nt) >= 5 & !(nt %in% raw_vocab)]
  if (!length(cand)) return(NA_character_)
  for (t in rt) {
    tl <- tolower(t)
    if (tl %in% nt || tl == "the") next
    for (w in cand) for (k in 2:(nchar(tl) - 1)) {
      s <- substr(tl, k + 1, nchar(tl))
      if (endsWith(w, s) && nchar(w) > nchar(s) &&
          substr(w, 1, nchar(w) - nchar(s)) %in% vocab) return(w)
    }
  }
  NA_character_
}

jaccard <- function(a, b) length(intersect(a, b)) / length(union(a, b))

initials_ok <- function(acr, expansion) {
  a <- strsplit(tolower(acr), "")[[1]]
  ini <- substr(tokz(tolower(expansion))[[1]], 1, 1)
  i <- 1L
  for (ch in ini) if (i <= length(a) && ch == a[i]) i <- i + 1L
  i > length(a)
}

vertex_flags <- function(nm) {
  tk <- tokz(nm); ntok <- lengths(tk)
  first_tok <- vapply(tk, `[`, "", 1); last_tok <- vapply(tk, \(x) x[length(x)], "")
  data.table(
    f_stop_edge   = first_tok %in% STOP_WORDS | last_tok %in% STOP_WORDS,
    f_ref         = str_detect(nm, REF_PREFIX),
    f_name_num    = str_detect(nm, "^[a-z]+_[0-9]+$") & !str_detect(nm, REF_PREFIX),
    f_badchar     = str_detect(stri_trans_nfc(stri_trans_general(nm, "Any-NFKC")), BAD_CHAR_RE),
    f_short       = nchar(nm) <= 3,
    f_generic     = ntok == 1 & nm %in% GENERIC,
    f_lone_letter = str_detect(nm, "_[a-z](_|$)"),
    f_long        = ntok >= 8,
    f_digit_heavy = str_count(nm, "[0-9]") / pmax(nchar(nm), 1) > 0.3,
    # digit inside a word (OCR: calif0ornia) or URL fragment (wwwfooorg)
    f_embedded_digit = str_detect(nm, "[a-z]{3}[0-9][a-z]{3}"),
    f_url_fragment   = str_detect(nm, "^www|(^|_)(http|https|html|pdf)(_|$)"))
}

top_n <- function(dt, n = 15) head(dt, n)
section <- function(txt) cat("\n", strrep("=", 70), "\n", txt, "\n", strrep("=", 70), "\n", sep = "")

# ---- global dictionary info (shared) --------------------------------------
gd <- build_global_dict()
dict_info <- gd[, .(dict_n_expansions = uniqueN(to),
                    dict_expansions = paste(unique(to), collapse = " | ")),
                by = .(acr = tolower(from))]

# ---- per-Region_Year alias table (mirrors build_customdt_for_ry in step 04) --
build_customdt_pre <- function(ry) {
  mined <- data.table(name = character(0), acronym = character(0), source = character(0))
  if (HAVE_ARROW) {
    cf <- list.files(clean_dir, pattern = "\\.parquet$", full.names = TRUE)
    cf <- cf[!is.na(region_year_key(cf)) & region_year_key(cf) == ry]
    rf <- list.files(raw_pages_dir, pattern = "\\.parquet$", full.names = TRUE)
    rf <- rf[!is.na(region_year_key(rf)) & region_year_key(rf) == ry]
    mined <- mine_acronyms(cf, rf)
    if (!"source" %in% names(mined)) mined$source <- character(nrow(mined))
  }
  acron <- copy(mined)
  if (nrow(acron) > 0L) setnames(acron, c("name", "acronym"), c("to", "from"))
  else acron <- data.table(to = character(0), from = character(0), source = character(0))
  customdt <- unique(rbind(acron, copy(gd)[, source := "dict"], fill = TRUE))
  customdt <- customdt[!is.na(to) & !is.na(from) & nchar(to) > 0 & nchar(from) > 0 & to != from]
  customdt$match_partial_entity <- TRUE
  list(mined = mined, customdt = unique(customdt, by = c("from", "to")))
}

# Same prefilter as step 04: keep aliases whose `from` occurs in some entity name.
prefilter_customdt <- function(customdt, edgenodelist) {
  hay <- tolower(unique(c(edgenodelist$nodelist$entity_name,
                          edgenodelist$edgelist$source, edgenodelist$edgelist$target)))
  hay <- hay[!is.na(hay)]
  from_lc <- tolower(customdt$from); to_lc <- tolower(customdt$to)
  keep <- rep(FALSE, nrow(customdt))
  repeat {
    text <- paste(hay, collapse = "\n")
    hit <- !keep & vapply(from_lc, grepl, logical(1), x = text, fixed = TRUE, USE.NAMES = FALSE)
    if (!any(hit)) break
    keep <- keep | hit
    hay <- unique(c(hay, to_lc[hit]))
  }
  customdt[keep]
}

# Re-run step 04's disambiguation on the raw extract (given the resolved alias
# table), capturing warnings. Returns raw name -> replayed name.
replay_disambiguation <- function(raw, customdt_resolved) {
  ex <- raw
  ex$nodelist <- copy(as.data.table(ex$nodelist))
  ex$edgelist <- copy(as.data.table(ex$edgelist))
  ex$nodelist$raw_entity_name <- ex$nodelist$entity_name
  ex$edgelist$source <- clean_entities(ex$edgelist$source)
  ex$edgelist$target <- clean_entities(ex$edgelist$target)
  ex$nodelist$entity_name <- clean_entities(ex$nodelist$entity_name)
  cdt <- prefilter_customdt(copy(customdt_resolved), ex)
  warns <- character(0)
  res <- withCallingHandlers(
    disambiguate_safe(from = as.list(cdt$from), to = as.list(cdt$to),
                      match_partial_entity = cdt$match_partial_entity,
                      textnet_extract = ex,
                      try_drop = "^US_|^U_S_|^United_States_|^UnitedStates_"),
    warning = function(w) { warns <<- c(warns, conditionMessage(w)); invokeRestart("muffleWarning") })
  list(nodes = as.data.table(res$nodelist)[, .(raw = raw_entity_name, final = entity_name)],
       warnings = data.table(message = warns))
}

# ---- audit one Region_Year ------------------------------------------------
audit_ry <- function(ry) {
  out_dir <- file.path(out_root, ry)
  dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
  stem <- paste0("extract_", ry, ".RDS")
  raw <- readRDS(file.path(raw_dir, stem))
  dis <- readRDS(file.path(dis_dir, stem))
  g   <- readRDS(file.path(uni_dir, stem))
  rn  <- as.data.table(raw$nodelist)
  dn  <- as.data.table(dis$nodelist)
  summ <- list(region_year = ry, arrow_mining = HAVE_ARROW)

  # -- crosswalk raw -> final ----------------------------------------------
  cw <- build_crosswalk(raw, dis)
  cw <- merge(cw, rn[, .(raw = entity_name, raw_type = entity_type, app = num_appearances)],
              by = "raw", all.x = TRUE)
  cw[, norm_raw := norm(raw)]
  cw[, changed := norm_raw != final]
  summ$raw_nodes <- nrow(rn)
  summ$disambiguated_nodes <- nrow(dn)
  summ$raw_names_without_destination <- sum(!rn$entity_name %in% cw$raw)
  summ$raw_names_with_multiple_destinations <- uniqueN(cw[n_final > 1, raw])
  summ$nodes_merged_away <- nrow(rn) - nrow(dn)

  # -- rewrite flags ---------------------------------------------------------
  ch <- cw[changed == TRUE]
  final_tok_n <- table(unlist(lapply(unique(cw$final), \(x) unique(tokz(x)[[1]]))))
  vocab <- names(final_tok_n[final_tok_n >= 3])
  dict_tok <- unique(unlist(tokz(tolower(c(gd$to, gd$from)))))
  raw_vocab <- unique(c(unlist(tokz(tolower(rn$entity_name))), dict_tok))
  ch[, glued_token := mapply(detect_glue, final, raw, MoreArgs = list(vocab, raw_vocab))]
  ch[, f_glued := !is.na(glued_token)]
  ch[, f_repeat := has_repeat(final)]
  ch[, ntok_raw := lengths(tokz(norm_raw))]
  ch[, ntok_final := lengths(tokz(final))]
  ch[, f_blowup := ntok_final - ntok_raw >= 4]
  ch[, f_gsa_suffix := endsWith(final, "_gsa") & !grepl("gsa", norm_raw)]
  stop_re <- paste0("^(", paste(STOP_WORDS, collapse = "|"), ")$")
  ch[, raw_is_acr := grepl("^(the_)?[A-Z][A-Z0-9]{1,7}$", raw)]
  ch[, share := mapply(function(r, f) {
       r <- tokz(r)[[1]]; r <- r[!grepl(stop_re, r)]
       if (length(r)) mean(r %in% tokz(f)[[1]]) else NA_real_
     }, norm_raw, final)]
  ch[, f_low_overlap := !raw_is_acr & ntok_raw >= 2 & share < 0.5]
  ch[, f_acr_expanded := raw_is_acr]
  flagc <- c("f_glued", "f_repeat", "f_blowup", "f_gsa_suffix", "f_low_overlap")
  ch[, issues := apply(.SD, 1, \(r) paste(flagc[r], collapse = ";")), .SDcols = flagc]
  rewrites <- ch[order(-app)]
  fwrite(rewrites[, .(raw, final, raw_type, app, issues, glued_token, share)],
         file.path(out_dir, "rewrites_all.csv"))
  suspicious <- rewrites[issues != ""]
  fwrite(suspicious[, .(raw, final, raw_type, app, issues, glued_token, share)],
         file.path(out_dir, "rewrites_suspicious.csv"))
  summ$rewritten_pairs <- nrow(rewrites)
  for (f in flagc) summ[[paste0("n_", f)]] <- sum(ch[[f]])
  summ$suspicious_pairs_app <- sum(suspicious$app, na.rm = TRUE)

  # -- many-to-one merge groups ------------------------------------------------
  grp <- cw[, .(n_raw = uniqueN(norm_raw), raws = list(unique(norm_raw)),
                app = sum(app, na.rm = TRUE)), by = final][n_raw >= 2]
  grp[, c("n_nonacr", "min_jaccard") := {
    r <- raws[[1]]
    keep <- r[!grepl("^(the_)?[a-z0-9]{2,8}$", r)]
    sets <- lapply(keep, \(x) setdiff(tokz(x)[[1]], STOP_WORDS))
    mj <- if (length(sets) >= 2 && length(sets) <= 40)
      min(combn(length(sets), 2, \(ix) jaccard(sets[[ix[1]]], sets[[ix[2]]]))) else NA_real_
    list(length(keep), mj)
  }, by = final]
  grp[, raws_txt := vapply(raws, paste, "", collapse = " | ")]
  merge_groups <- grp[order(-app), .(final, n_raw, n_nonacr, min_jaccard, app, raws_txt)]
  fwrite(merge_groups, file.path(out_dir, "merge_groups.csv"))
  overmerge <- merge_groups[n_nonacr >= 2 & min_jaccard < 0.3][order(-app)]
  summ$merge_groups <- nrow(merge_groups)
  summ$merge_groups_low_similarity <- nrow(overmerge)

  # -- acronym resolution ------------------------------------------------------
  tk_rows <- cw[, .(tk = tokz(raw)[[1]]), by = .(raw, final, app)][is_acr(tk)]
  tk_rows[, acr := tolower(tk)]
  tk_rows[, resolved := mapply(\(a, f) !(a %in% tokz(f)[[1]]), acr, final)]
  # whole = the node is just the acronym; compound = acronym is one token of a longer name
  tk_rows[, whole := tolower(sub("^the_", "", raw)) == acr]
  acr_tab <- tk_rows[, .(n_nodes_resolved = sum(resolved),
                         n_nodes_unresolved = sum(!resolved),
                         resolved_whole = sum(resolved & whole),
                         resolved_compound = sum(resolved & !whole),
                         unresolved_compound = sum(!resolved & !whole),
                         app_resolved = sum(app[resolved], na.rm = TRUE),
                         app_unresolved = sum(app[!resolved], na.rm = TRUE)), by = acr]
  alone <- cw[grepl("^(the_)?[A-Z][A-Z0-9]{1,7}$", raw)][, acr := tolower(sub("^the_", "", raw))]
  alone <- alone[order(-app), .(top_final = first(final)), by = acr]
  acr_tab <- merge(acr_tab, alone, by = "acr", all.x = TRUE)
  acr_tab <- merge(acr_tab, dict_info, by = "acr", all.x = TRUE)

  cd <- build_customdt_pre(ry)
  mined_dt <- cd$mined
  if (nrow(mined_dt) > 0L) {
    mm <- mined_dt[, .(acr = tolower(acronym), mined_expansion = name, mined_source = source)]
    acr_tab <- merge(acr_tab, unique(mm, by = "acr"), by = "acr", all.x = TRUE)
  } else acr_tab[, c("mined_expansion", "mined_source") := NA_character_]

  # outcome of alias conflicts (does resolve_dup_from keep / drop each alias?)
  customdt <- cd$customdt
  post <- resolve_dup_from(copy(customdt))
  dup_aliases <- customdt[, .N, by = .(from = from)][N > 1L, from]
  conflicts <- rbindlist(lapply(dup_aliases, function(f) {
    grp <- customdt[from == f]
    kept <- post[from == f, to]
    data.table(alias = f, n_expansions = nrow(grp),
               expansions = paste0(grp$to, " [", ifelse(is.na(grp$source), "?", grp$source), "]", collapse = " | "),
               outcome = if (!length(kept)) (if (HAVE_ARROW) "dropped" else "dropped_UNVERIFIED_dict_only") else
                 if ("frontmatter" %in% grp$source) "frontmatter_won" else "nested_longest",
               kept = if (length(kept)) kept[1] else NA_character_)
  }))
  conflicts[, acr := tolower(alias)]
  conflicts[, in_region_year := acr %in% acr_tab$acr]
  fwrite(conflicts, file.path(out_dir, "alias_conflicts.csv"))
  conf_join <- conflicts[, .(acr, conflict_outcome = outcome, conflict_expansions = expansions)]
  acr_tab <- merge(acr_tab, conf_join, by = "acr", all.x = TRUE)

  # -- replay step 04 on the raw extract and capture textNet's warnings ------------
  # textNet silently switches partial matching OFF for (a) aliases that are a
  # substring of their own expansion and (b) aliases found inside other
  # expansions (see disambiguate()). Both are reported as warnings, which the
  # pipeline log does not keep; capture them here.
  rp <- replay_disambiguation(raw, customdt_resolved = post)
  fwrite(rp$warnings, file.path(out_dir, "textnet_warnings.csv"))
  rp_cw <- merge(rp$nodes, cw[, .(raw, final_saved = final)], by = "raw")
  summ$replay_match_saved <- round(mean(rp_cw$final == rp_cw$final_saved), 3)
  fwrite(rp_cw[final != final_saved, .(raw, final_replay = final, final_saved)],
         file.path(out_dir, "replay_differences.csv"))
  summ$replay_warnings <- nrow(rp$warnings)
  customdt_f <- prefilter_customdt(copy(post), list(
    nodelist = data.table(entity_name = clean_entities(rn$entity_name)),
    edgelist = data.table(source = character(0), target = character(0))))
  customdt_f[, substring_of_to := mapply(\(f, t) isTRUE(any(stringr::str_detect(t, f))), from, to)]
  summ$aliases_applicable <- nrow(customdt_f)
  summ$aliases_partial_disabled_substring <- sum(customdt_f$substring_of_to)

  acr_tab[, nchar_acr := nchar(acr)]
  acr_tab[, status := fcase(
    n_nodes_unresolved == 0, "resolved_everywhere",
    n_nodes_resolved > 0 & resolved_compound == 0 & unresolved_compound > 0, "whole_name_only_partial_not_firing",
    n_nodes_resolved > 0, "INCONSISTENT",
    !is.na(conflict_outcome) & grepl("dropped", conflict_outcome), "dropped_by_conflict_rule",
    !is.na(mined_expansion) & mined_source == "intext" & dict_n_expansions > 1, "intext_def_ignored_dict_conflict",
    !is.na(dict_n_expansions) & dict_n_expansions == 1, "dict_alias_not_applied",
    !is.na(mined_expansion), "mined_not_applied",
    default = "no_expansion_known")]
  acr_tab <- acr_tab[order(-(app_unresolved + app_resolved))]
  fwrite(acr_tab, file.path(out_dir, "acronym_status.csv"))
  if (nrow(mined_dt) > 0L) {
    mined_dt[, initials_ok := mapply(initials_ok, acronym, name)]
    fwrite(mined_dt[order(initials_ok)], file.path(out_dir, "mined_acronyms.csv"))
    summ$mined_acronyms <- nrow(mined_dt)
    summ$mined_initials_mismatch <- sum(!mined_dt$initials_ok)
  }
  summ$acronym_tokens <- nrow(acr_tab)
  for (s in unique(acr_tab$status)) summ[[paste0("acr_", s)]] <- sum(acr_tab$status == s)
  summ$short_alias_fired <- sum(acr_tab$n_nodes_resolved > 0 & acr_tab$nchar_acr <= 3)

  # -- the final graph: messy nodes ---------------------------------------------
  vd <- as.data.table(igraph::as_data_frame(g, what = "vertices"))
  vd[, deg := igraph::degree(g)]
  if (!"entity_type" %in% names(vd)) vd[, entity_type := NA_character_]
  fl <- vertex_flags(vd$name)
  vd <- cbind(vd[, .(name, entity_type, raw_entity_name, num_appearances, deg)], fl)
  flcols <- names(fl)
  vd[, n_flags := rowSums(.SD), .SDcols = flcols]
  vd[, flags := apply(.SD, 1, \(r) paste(flcols[r], collapse = ";")), .SDcols = flcols]
  messy <- vd[n_flags > 0][order(-deg, -num_appearances)]
  fwrite(messy, file.path(out_dir, "messy_vertices.csv"))
  summ$vertices <- nrow(vd)
  summ$isolates <- sum(vd$deg == 0)
  summ$messy_vertices <- nrow(messy)
  for (f in flcols) summ[[paste0("v_", f)]] <- sum(vd[[f]])

  # -- near-duplicate vertices (same entity under variant names) -----------------
  nd_key <- function(x) {
    x <- sub("^(state_of_california_|california_|us_|u_s_|united_states_|federal_|state_|county_of_|city_of_|town_of_)", "", x)
    x <- sub("_gsa$", "", x)
    gsub("_(of|the|and|for)(?=_)", "", x, perl = TRUE)
  }
  vd[, nd_key := nd_key(name)]
  near_dups <- vd[, if (.N > 1) .(n = .N, app = sum(num_appearances, na.rm = TRUE),
                                  names = paste0(name, " (deg ", deg, ")", collapse = " | ")),
                  by = nd_key][order(-app)]
  fwrite(near_dups, file.path(out_dir, "near_duplicate_vertices.csv"))
  summ$near_duplicate_groups <- nrow(near_dups)

  # -- step 05 losses ---------------------------------------------------------------
  de <- as.data.table(dis$edgelist)
  letters_ok <- function(x) nchar(str_remove_all(x, "[^a-z_]")) > 1L
  e_na   <- is.na(de$source) | is.na(de$target)
  e_let  <- !e_na & !(letters_ok(de$source) & letters_ok(de$target))
  summ$edges_in <- nrow(de)
  summ$edges_na_endpoint <- sum(e_na)
  summ$edges_missing_target_only <- sum(!is.na(de$source) & is.na(de$target))
  summ$edges_missing_source_only <- sum(is.na(de$source) & !is.na(de$target))
  summ$edges_letter_filter <- sum(e_let)
  summ$edges_multiplex_kept <- nrow(de) - sum(e_na) - sum(e_let)
  summ$edges_uniplex <- igraph::ecount(g)
  dropped_nodes <- dn[!entity_name %in% vd$name, .(entity_name, raw_entity_name, entity_type, num_appearances)]
  fwrite(dropped_nodes[order(-num_appearances)], file.path(out_dir, "nodes_dropped_by_step05.csv"))
  summ$nodes_dropped_step05 <- nrow(dropped_nodes)
  # Entities whose edges are all incomplete (NA on the other side) -> isolates
  na_side <- rbind(de[is.na(target) & !is.na(source), .(name = source)],
                   de[is.na(source) & !is.na(target), .(name = target)])[, .(n_incomplete_edges = .N), by = name]
  iso <- merge(vd[deg == 0, .(name, entity_type, num_appearances)], na_side, by = "name", all.x = TRUE)
  summ$isolates_with_incomplete_edges <- sum(!is.na(iso$n_incomplete_edges))
  types <- vd[, .(n = .N, isolates = sum(deg == 0), messy = sum(n_flags > 0),
                  mean_deg = round(mean(deg), 1)), by = entity_type][order(-n)]
  fwrite(types, file.path(out_dir, "entity_type_summary.csv"))

  # ---- console report --------------------------------------------------------
  section(paste("REGION_YEAR:", ry))
  cat("arrow acronym mining available:", HAVE_ARROW, "\n")
  cat(sprintf("raw nodes %d -> disambiguated %d (%d merged away) -> graph vertices %d (%d isolates, %.0f%%)\n",
              nrow(rn), nrow(dn), nrow(rn) - nrow(dn), nrow(vd), sum(vd$deg == 0),
              100 * mean(vd$deg == 0)))
  cat(sprintf("edges: %d in; %d NA endpoint; %d letter filter; %d in multiplex; %d uniplex\n",
              nrow(de), sum(e_na), sum(e_let), summ$edges_multiplex_kept, igraph::ecount(g)))
  cat(sprintf("rewritten raw names: %d; with suspicious flags: %d\n", nrow(rewrites), nrow(suspicious)))
  cat("\nentity types:\n"); print(types)

  cat("\n-- Suspicious rewrites, by flag --\n")
  print(melt(ch[, c("raw", flagc), with = FALSE], id.vars = "raw")[value == TRUE, .N, by = variable])
  for (f in flagc) {
    cat("\n[", f, "] top by appearances\n", sep = "")
    print(top_n(ch[get(f) == TRUE][order(-app), .(raw, final, app)], 8))
  }
  cat("\n-- Merge groups with dissimilar members (possible over-merging) --\n")
  print(top_n(overmerge[, .(final, n_raw, min_jaccard, app, raws_txt = substr(raws_txt, 1, 110))], 12))

  cat("\n-- Acronym status (by tokens) --\n")
  print(acr_tab[, .(n_acronyms = .N, app = sum(app_resolved + app_unresolved)), by = status][order(-app)])
  cat("\nTop unresolved/inconsistent acronyms by appearances:\n")
  print(top_n(acr_tab[status != "resolved_everywhere"][order(-(app_unresolved))][, .(
    acr, status, n_nodes_resolved, n_nodes_unresolved, app_unresolved,
    dict = substr(dict_expansions, 1, 60), mined = substr(mined_expansion, 1, 40), mined_source)], 25))
  cat("\nAlias conflicts present in this Region_Year:\n")
  print(conflicts[in_region_year == TRUE, .(alias, outcome, expansions = substr(expansions, 1, 120))])

  cat("\n-- Step 05 / isolates --\n")
  cat(sprintf("nodes dropped by letter/NA filter: %d; isolates with incomplete edges: %d of %d\n",
              nrow(dropped_nodes), summ$isolates_with_incomplete_edges, sum(vd$deg == 0)))
  print(top_n(dropped_nodes[order(-num_appearances)], 10))

  cat("\n-- Near-duplicate vertices (same entity, variant names) --\n")
  print(top_n(near_dups[, .(nd_key, n, app, names = substr(names, 1, 120))], 12))

  cat("\n-- Messy vertices in final graph (06b-style flags) --\n")
  print(data.table(flag = flcols, n = vapply(flcols, \(f) sum(vd[[f]]), 1L)))
  print(top_n(messy[, .(name, entity_type, num_appearances, deg, flags)], 20))

  as.data.table(lapply(summ, \(x) as.character(x)))
}

# ---- run ---------------------------------------------------------------------
summaries <- rbindlist(lapply(RYS, audit_ry), fill = TRUE)
dir.create(out_root, recursive = TRUE, showWarnings = FALSE)
fwrite(summaries, file.path(out_root, "summary.csv"))
cat("\nWrote per-Region_Year CSVs and summary.csv to", out_root, "\n")
invisible(summaries)
