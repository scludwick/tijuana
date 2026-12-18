# 04b_build_entity_crosswalk.R
# Corpus entity crosswalk: groups surface variants of the same entity name
# within a region across its plan years (tier 1) and then, more cautiously,
# across regions (tier 2). Deterministic; borderline pairs are written out for
# the Claude pre-screen (04c) and human review rather than merged.
#
# Ground rules: precision over recall (an unmerged duplicate beats a false
# merge), and nominal evidence only (names are matched because their strings
# say so, never on outside knowledge that differently named things are the
# same). Rules and tiers are documented in code/entity_matching.R.
#
# Tier 1 (within region, all years; blocking = Region_XX):
#   auto merges   key / spacing / dict_anchor / typo
#   parent links  subunit (child stays its own node, gets parent ids)
#   review        word_order / plural / edit_distance / truncation /
#                 elaboration / jurisdiction_prefix
# Tier 2 (across regions; units = tier-1 clusters):
#   eligible      ORG names with a distinctive token, dictionary-anchored
#                 names, statewide laws (Proposition 84, SB 375). Role-only
#                 names (rwmg, regional_board) and non-dictionary places
#                 (every region has a "Mill Creek") stay region-scoped.
#   auto links    same dictionary anchor; same merge key when the name is a
#                 statewide law, a "City of X"/"X County" name, or an ORG
#                 name with >= 3 content tokens
#   review        other same-key pairs (cross_region_exact) and fuzzy pairs
# Generic referents (project, we, region, county, ...) are flagged and never
# matched. Overrides in code/dicts/entity_overrides.csv win over everything.
#
# Inputs:
#   disambiguated_extracted_networks/extract_<Region_Year>.RDS   (from 04)
#   entity_resolution/alias_maps/<Region_Year>.csv               (from 04)
#   code/dicts/*.csv, code/dicts/eng_words.rda
#   code/dicts/entity_overrides.csv     name_a, region_a, name_b, region_b,
#                                       decision (merge|no_merge|parent|generic),
#                                       source (human|llm), note
#       region_* blank = any region (within-region decision); "*" on both
#       sides = a cross-region decision applying to every region where the
#       names occur. decision "parent": name_a is the parent of name_b.
#       decision "generic": name_a is not a named entity (name_b blank).
#   Generic names are never matched, and their ids are scoped to their
#   Region_Year (document), so they are never grouped across documents.
# Outputs (tijuanabox/core_data/entity_resolution/):
#   entity_crosswalk.csv     one row per (ry, entity_name)
#   review_candidates.csv    undecided borderline pairs (input to 04c)
#   precision_sample.csv     random auto-merged pairs per rule, to hand-label
#   cluster_log.csv          clusters broken up by the sanity checks
#
# Always rebuilds (cheap, and must reflect the current overrides).
# Run from the repo root:  Rscript code/04b_build_entity_crosswalk.R

suppressPackageStartupMessages({
  library(data.table)
  library(stringr)
})
source("code/utils.R")
source("code/entity_matching.R")

in_dir     <- "tijuanabox/core_data/disambiguated_extracted_networks"
alias_dir  <- "tijuanabox/core_data/entity_resolution/alias_maps"
out_dir    <- "tijuanabox/core_data/entity_resolution"
overrides_csv <- file.path(DICT_DIR, "entity_overrides.csv")
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

MAX_CLUSTER   <- .env_int("XWALK_MAX_CLUSTER", 25L)  # within-region cluster cap
SAMPLE_PER_RULE <- .env_int("XWALK_SAMPLE_PER_RULE", 150L)
GPE_NAME_RE   <- "^((city|county|town)_of_[a-z0-9_]+|[a-z0-9_]+_(county|city))$"

region_of <- function(ry) sub("_[0-9]{4}$", "", ry)

# === 1. Load nodelists =======================================================
files <- testing_filter(sort(list.files(in_dir, pattern = "\\.RDS$", full.names = TRUE)))
if (!length(files)) stop("No disambiguated extracts in ", in_dir, ". Run 04 first.")
message("Loading ", length(files), " disambiguated extract(s)...")
nl <- rbindlist(lapply(files, function(f) {
  x <- as.data.table(readRDS(f)$nodelist)
  x[, ry := sub("^extract_", "", sub("\\.RDS$", "", basename(f)))]
  x[, .(ry, entity_name, entity_type, raw_entity_name, num_appearances)]
}))
nl <- nl[!is.na(entity_name) & nzchar(entity_name)]
nl[, region := region_of(ry)]
nl[, family := unname(TYPE_FAMILY[entity_type])]

# Name table per region: the family is the appearance-weighted majority over
# in-scope types; a name with no in-scope type is out of scope (identity).
fam <- nl[!is.na(family), .(w = sum(num_appearances)), by = .(region, entity_name, family)]
setorder(fam, region, entity_name, -w, family)
fam <- unique(fam, by = c("region", "entity_name"))
raw_top <- nl[, .(w = sum(num_appearances)), by = .(region, entity_name, raw_entity_name)]
setorder(raw_top, region, entity_name, -w)
raw_top <- raw_top[, .(raw = paste(head(raw_entity_name, 3), collapse = " | ")),
                   by = .(region, entity_name)]
names_dt <- nl[, .(apps = sum(num_appearances), n_ry = uniqueN(ry),
                   rys = paste(sort(unique(sub("^Region_[^_]+_", "", ry))), collapse = ",")),
               by = .(region, entity_name)]
names_dt <- merge(names_dt, fam[, .(region, entity_name, family)],
                  by = c("region", "entity_name"), all.x = TRUE)
names_dt <- merge(names_dt, raw_top, by = c("region", "entity_name"), all.x = TRUE)
setnames(names_dt, "entity_name", "name")

# Alias provenance from step 04: which alias sources rewrote into each name.
alias_files <- list.files(alias_dir, pattern = "\\.csv$", full.names = TRUE)
alias_src <- if (length(alias_files)) {
  am <- rbindlist(lapply(alias_files, fread), fill = TRUE)[!is.na(to) & to != ""]
  am[, `:=`(region = region_of(ry), name = tolower(to))]
  am[, .(alias_src = paste(head(unique(paste0(source, ":", from)), 4), collapse = " ; ")),
     by = .(region, name)]
} else data.table(region = character(0), name = character(0), alias_src = character(0))
names_dt <- merge(names_dt, alias_src, by = c("region", "name"), all.x = TRUE)
message("  ", nrow(names_dt), " (region, name) pairs across ",
        uniqueN(names_dt$region), " region(s)")

# === 2. Knowledge + overrides ================================================
dict <- build_dict_index()
wk   <- load_word_knowledge(dict$tokens)

ov <- if (file.exists(overrides_csv)) fread(overrides_csv, colClasses = "character") else
  data.table()
need <- c("name_a", "region_a", "name_b", "region_b", "decision", "source", "note")
for (cc in setdiff(need, names(ov))) ov[, (cc) := character(0)]
ov[is.na(region_a), region_a := ""]; ov[is.na(region_b), region_b := ""]
bad_dec <- setdiff(unique(ov$decision), c("merge", "no_merge", "parent", "generic"))
if (length(bad_dec)) stop("Unknown decision(s) in ", overrides_csv, ": ", paste(bad_dec, collapse = ", "))
message("  overrides: ", nrow(ov), " row(s)")

# overrides that apply inside one region, as row-index pairs of `nmr`
region_overrides <- function(nmr, R, decision_) {
  o <- ov[decision == decision_ & (region_a %in% c("", R)) & (region_b %in% c("", R)) &
          !(nzchar(region_a) & nzchar(region_b) & region_a != region_b)]
  if (!nrow(o)) return(data.table(a = integer(0), b = integer(0)))
  p <- data.table(a = match(o$name_a, nmr$name), b = match(o$name_b, nmr$name))
  p[!is.na(a) & !is.na(b) & a != b]
}

# === 3. Tier 1: within region ================================================
in_scope <- !is.na(names_dt$family)
regions  <- sort(unique(names_dt$region))
res_names <- list(); res_review <- list(); res_auto <- list(); res_log <- list()
res_parent <- list()

for (R in regions) {
  nmr <- names_dt[region == R & !is.na(family)]
  if (!nrow(nmr)) next
  nmr <- prepare_names(nmr, wk, dict)
  # "generic" overrides (a reviewer said the name is not a named entity)
  gen_ov <- ov[decision == "generic" & region_a %in% c("", "*", R), name_a]
  nmr[name %in% gen_ov, generic := TRUE]
  pr  <- generate_pairs(nmr, wk)

  auto <- pr[tier == "auto", .(a, b, rule)]
  om   <- region_overrides(nmr, R, "merge")
  if (nrow(om)) auto <- rbind(auto, om[, rule := "override"])
  nm_  <- region_overrides(nmr, R, "no_merge")
  cl   <- cluster_names(nmr, auto, no_merge = nm_, max_size = MAX_CLUSTER)
  if (nrow(cl$log)) res_log[[R]] <- cl$log[, `:=`(region = R, tier = "region")]
  nmr[, cluster := cl$cluster]
  nmr[, region_canonical := pick_canonical(nmr, cluster)]
  nmr[, region_entity_id := paste0(R, "::", region_canonical)]

  # rules by which each name joined its cluster
  same <- auto[nmr$cluster[a] == nmr$cluster[b]]
  rl <- rbind(same[, .(r = a, rule)], same[, .(r = b, rule)])
  rl <- rl[, .(match_rule = paste(sort(unique(rule)), collapse = "+")), by = r]
  nmr[, match_rule := rl$match_rule[match(seq_len(.N), rl$r)]]
  nmr[, match_tier := fifelse(is.na(match_rule), "identity",
                       fifelse(grepl("override", match_rule), "override", "auto"))]

  # parent links (child -> most specific parent), from rules + overrides
  par <- pr[tier == "parent", .(p = a, c = b)]
  op  <- region_overrides(nmr, R, "parent")
  if (nrow(op)) par <- rbind(par, op[, .(p = a, c = b)])
  par <- par[nmr$cluster[p] != nmr$cluster[c]]
  if (nrow(par)) {
    par[, plen := nchar(nmr$name[p])]
    setorder(par, c, -plen)
    par <- unique(par, by = "c")
    res_parent[[R]] <- data.table(region = R, child = nmr$name[par$c], parent = nmr$name[par$p])
  }

  # review candidates: not already together, not decided by an override
  rv <- pr[tier == "review" & nmr$cluster[a] != nmr$cluster[b]]
  if (nrow(rv)) {
    res_review[[R]] <- data.table(
      scope = "region", rule = rv$rule,
      region_a = R, name_a = nmr$name[rv$a], region_b = R, name_b = nmr$name[rv$b])
  }
  if (nrow(same)) {
    res_auto[[R]] <- data.table(tier = "region", rule = same$rule, region_a = R,
                                name_a = nmr$name[same$a], region_b = R,
                                name_b = nmr$name[same$b])
  }
  res_names[[R]] <- nmr[, .(region, name, family, apps, n_ry, generic, anchor_id,
                            distinctive, region_entity_id, region_canonical,
                            match_rule, match_tier, key)]
  message(sprintf("  %-10s %5d names  %4d auto edges  %4d review  %3d parent",
                  R, nrow(nmr), nrow(same), nrow(rv), if (nrow(par)) nrow(par) else 0L))
}
rn <- rbindlist(res_names)

# === 4. Tier 2: across regions ===============================================
# Units are the tier-1 clusters (non-generic only).
message("Tier 2: cross-region linking...")
rc <- rn[generic == FALSE, .(
  canonical = region_canonical[1], family = family[1],
  anchor = { a <- unique(na.omit(anchor_id)); if (length(a) == 1L) a else NA_character_ },
  distinctive = any(distinctive), apps = sum(apps),
  keys = list(unique(key))), by = .(region, region_entity_id)]
rc[, ckey := normalize_name_key(canonical)]
rc[, n_content := lengths(lapply(name_tokens(ckey), function(t) t[!t %in% .MATCH_FUNCTION_WORDS]))]
rc[, statewide_law := family == "LAW" & grepl(STATEWIDE_LAW_RE, ckey)]
rc[, eligible := !is.na(anchor) | statewide_law | (family == "ORG" & distinctive)]
rc[, auto_ok := !is.na(anchor) | statewide_law |
     (family == "ORG" & distinctive & (n_content >= 3L | grepl(GPE_NAME_RE, ckey)))]
el <- rc[eligible == TRUE]
el[, i := .I]

# exact links: shared merge key (any member) or shared dictionary anchor
kx <- el[, .(k = unlist(keys)), by = .(i, region, family)]
kp <- kx[kx, on = .(k, family), allow.cartesian = TRUE, nomatch = 0L][i < i.i & region != i.region]
kp <- unique(kp[, .(a = i, b = i.i)])
ap <- el[!is.na(anchor)][el[!is.na(anchor)], on = .(anchor, family), allow.cartesian = TRUE,
                         nomatch = 0L][i < i.i & region != i.region, .(a = i, b = i.i)]
cross_auto <- rbindlist(list(
  data.table(a = integer(0), b = integer(0), rule = character(0)),
  if (nrow(ap)) ap[, rule := "cross_dict_anchor"],
  if (nrow(kp)) kp[el$auto_ok[a] & el$auto_ok[b]][, rule := "cross_key"]))
cross_auto <- unique(cross_auto, by = c("a", "b"))
cross_review <- if (nrow(kp)) kp[!(el$auto_ok[a] & el$auto_ok[b])][, rule := "cross_region_exact"] else
  data.table(a = integer(0), b = integer(0), rule = character(0))

# fuzzy pairs among eligible ORG/LAW canonical names in different regions;
# everything fuzzy across regions is review-only (typos too)
fz <- el[family %in% c("ORG", "LAW"),
         .(i, name = canonical, family, apps, region)]
fz <- prepare_names(fz, wk, dict)
fz[, generic := FALSE]
fp <- generate_pairs(fz, wk, allow_typo_auto = FALSE)
fp <- fp[tier == "review" & fz$region[a] != fz$region[b], .(a = fz$i[a], b = fz$i[b], rule)]
fp <- fp[!paste(pmin(a, b), pmax(a, b)) %in% paste(pmin(cross_auto$a, cross_auto$b), pmax(cross_auto$a, cross_auto$b))]
fp[, rule := paste0("cross_", rule)]
cross_review <- rbind(cross_review, fp)

# cross-region overrides (units are tier-1 clusters: map names -> cluster)
unit_of <- function(nm_, rg) {
  hit <- rn[name == nm_ & (rg %in% c("", "*") | region == rg)]
  el$i[match(hit$region_entity_id, el$region_entity_id)]
}
ov_cross <- function(decision_) {
  # cross-region overrides: regions differ, or "*" (any region; from the
  # name-pair rows of review_candidates.csv)
  o <- ov[decision == decision_ & nzchar(region_a) & nzchar(region_b) &
          (region_a != region_b | region_a == "*")]
  if (!nrow(o)) return(data.table(a = integer(0), b = integer(0)))
  rbindlist(lapply(seq_len(nrow(o)), function(r) {
    ua <- unit_of(o$name_a[r], o$region_a[r]); ub <- unit_of(o$name_b[r], o$region_b[r])
    ua <- ua[!is.na(ua)]; ub <- ub[!is.na(ub)]
    if (!length(ua) || !length(ub)) return(NULL)
    p <- CJ(a = ua, b = ub)
    p[a != b]
  }))
}
om_x <- ov_cross("merge")
if (nrow(om_x)) cross_auto <- rbind(cross_auto, om_x[, rule := "override"])
nm_x <- ov_cross("no_merge")

# `name` is the display canonical (pick_canonical picks the corpus label from it)
el_nm <- el[, .(name = canonical, apps, anchor_id = anchor, key = ckey)]
same_region_twice <- function(members) {
  if (anyDuplicated(el$region[members])) "same_region_twice" else NA_character_
}
ccl <- cluster_names(el_nm, cross_auto, no_merge = nm_x, max_size = .Machine$integer.max,
                     extra_check = same_region_twice)
if (nrow(ccl$log)) res_log[["cross"]] <- ccl$log[, `:=`(region = "", tier = "cross_region")]
el[, ccluster := ccl$cluster]
el[, corpus_canonical := pick_canonical(el_nm, ccluster)]
el[, n_regions := uniqueN(region), by = ccluster]
el[, linked := n_regions > 1L | !is.na(anchor)]

# corpus ids: the canonical name for linked/anchored clusters; the region id
# otherwise. A canonical used by two different corpus clusters keeps its bare
# form only for the widest one; others fall back to region id / "#k".
el[, corpus_entity_id := fifelse(linked, corpus_canonical, region_entity_id)]
dupc <- el[linked == TRUE, .(n_regions = n_regions[1], apps_c = sum(apps)),
           by = .(corpus_entity_id, ccluster)]
setorder(dupc, corpus_entity_id, -n_regions, -apps_c)
dupc[, k := seq_len(.N), by = corpus_entity_id]
dupc <- dupc[k > 1L]
if (nrow(dupc)) {
  for (r in seq_len(nrow(dupc))) {
    w <- el$ccluster == dupc$ccluster[r]
    el[w, corpus_entity_id := if (dupc$n_regions[r] > 1L)
         paste0(corpus_canonical, "#", dupc$k[r]) else region_entity_id]
  }
}
# (by reference: el's row order must not change, pair indices point into it)
el[, cross_tier := fifelse(n_regions > 1L, "linked", "region_only")]
stopifnot(identical(el$i, seq_len(nrow(el))))
message(sprintf("  %d eligible region clusters -> %d corpus clusters (%d span >1 region); %d cross auto edges, %d cross review pairs",
                nrow(el), uniqueN(el$ccluster), uniqueN(el[n_regions > 1L]$ccluster),
                nrow(cross_auto), nrow(cross_review)))

# === 5. Assemble the crosswalk ===============================================
rn <- merge(rn, el[, .(region_entity_id, corpus_entity_id, corpus_canonical, cross_tier)],
            by = "region_entity_id", all.x = TRUE)
rn[is.na(corpus_entity_id), `:=`(corpus_entity_id = region_entity_id,
                                 corpus_canonical = region_canonical,
                                 cross_tier = "region_only")]
rn[generic == TRUE, cross_tier := "generic"]

par <- rbindlist(res_parent)
if (nrow(par)) {
  par <- merge(par, rn[, .(region, parent = name, parent_region_entity_id = region_entity_id,
                           parent_corpus_entity_id = corpus_entity_id)],
               by = c("region", "parent"))
  rn <- merge(rn, par[, .(region, name = child, parent_name = parent,
                          parent_region_entity_id, parent_corpus_entity_id)],
              by = c("region", "name"), all.x = TRUE)
} else {
  rn[, `:=`(parent_name = NA_character_, parent_region_entity_id = NA_character_,
            parent_corpus_entity_id = NA_character_)]
}

# per (ry, entity_name) rows; out-of-scope names map to themselves
ryn <- nl[, .(w = sum(num_appearances)), by = .(ry, region, entity_name, entity_type)]
setorder(ryn, ry, entity_name, -w)
ryn <- unique(ryn, by = c("ry", "entity_name"))[, w := NULL]
xw <- merge(ryn, rn, by.x = c("region", "entity_name"), by.y = c("region", "name"), all.x = TRUE)
xw[is.na(region_entity_id), `:=`(
  region_entity_id = paste0(region, "::", entity_name), corpus_entity_id = paste0(region, "::", entity_name),
  region_canonical = entity_name, corpus_canonical = entity_name,
  match_tier = "out_of_scope", cross_tier = "out_of_scope", generic = FALSE)]
xw[generic == TRUE, match_tier := "generic"]
xw[!is.na(parent_name) &
   paste(region, parent_name) %in% rn[generic == TRUE, paste(region, name)],
   `:=`(parent_name = NA_character_, parent_region_entity_id = NA_character_,
        parent_corpus_entity_id = NA_character_)]
# Generics are never grouped across documents: "the project" in one plan is
# not "the project" in another. Their ids are scoped to the Region_Year, so
# within one plan the same generic string is still one node.
xw[generic == TRUE, `:=`(region_entity_id = paste0(ry, "::", entity_name),
                         corpus_entity_id = paste0(ry, "::", entity_name),
                         parent_name = NA_character_,
                         parent_region_entity_id = NA_character_,
                         parent_corpus_entity_id = NA_character_)]
xw[, canonical_label := corpus_canonical]
xw <- xw[, .(ry, region, entity_name, entity_type, family,
             region_entity_id, corpus_entity_id, canonical_label, region_canonical,
             parent_name, parent_region_entity_id, parent_corpus_entity_id,
             match_tier, match_rule, cross_tier, is_generic = generic, anchor_id)]
setorder(xw, ry, entity_name)
atomic_write(file.path(out_dir, "entity_crosswalk.csv"), function(p) fwrite(xw, p))

# === 6. Review candidates ====================================================
info <- names_dt[, .(region, name, family, apps, rys, raw, alias_src)]
rv <- rbindlist(res_review)
if (nrow(cross_review)) {
  # One row per distinct name pair, not per region pair (a name present in
  # 8 regions would otherwise give 28 rows). A decision on the pair applies
  # to every region listed; overrides record it with region "*".
  cr <- data.table(rule = cross_review$rule,
    ra = el$region[cross_review$a], na = el$canonical[cross_review$a],
    rb = el$region[cross_review$b], nb = el$canonical[cross_review$b])
  sw <- cr$na > cr$nb
  cr[sw, `:=`(na = nb, nb = na, ra = rb, rb = ra)]
  cr <- cr[, .(region_a = paste(sort(unique(c(ra, if (na[1] == nb[1]) rb))), collapse = ";"),
               region_b = paste(sort(unique(c(rb, if (na[1] == nb[1]) ra))), collapse = ";")),
           by = .(rule, name_a = na, name_b = nb)]
  rv <- rbind(rv, data.table(scope = "cross_region", rule = cr$rule,
    region_a = cr$region_a, name_a = cr$name_a, region_b = cr$region_b, name_b = cr$name_b))
}
if (nrow(rv)) {
  # drop pairs that ended up together or that an override already decided
  idmap <- rn[, .(region, name, corpus_entity_id)]
  # a cross row is dropped only if every listed cluster is already one entity
  ids_of <- function(regs, nm_) {
    r <- strsplit(regs, ";", fixed = TRUE)
    lapply(seq_along(nm_), function(k) idmap$corpus_entity_id[idmap$name == nm_[k] & idmap$region %in% r[[k]]])
  }
  ia <- ids_of(rv$region_a, rv$name_a); ib <- ids_of(rv$region_b, rv$name_b)
  together <- vapply(seq_along(ia), function(k) {
    u <- unique(c(ia[[k]], ib[[k]])); length(u) == 1L }, logical(1))
  rv <- rv[!together]
  if (nrow(ov)) {
    dk <- c(paste(ov$name_a, ov$name_b), paste(ov$name_b, ov$name_a))
    rv <- rv[!paste(name_a, name_b) %in% dk]
  }
  # per-side info; for multi-region cross rows, apps are summed over the
  # listed regions and the rest comes from the first region
  for (s in c("a", "b")) {
    regs <- strsplit(rv[[paste0("region_", s)]], ";", fixed = TRUE)
    nms  <- rv[[paste0("name_", s)]]
    m <- match(paste(vapply(regs, `[`, "", 1L), nms), paste(info$region, info$name))
    for (col in c("family", "rys", "raw", "alias_src"))
      set(rv, j = paste0(col, "_", s), value = info[[col]][m])
    ap <- info[, .(region, name, apps)]
    set(rv, j = paste0("apps_", s), value = vapply(seq_along(nms), function(k)
      sum(ap$apps[ap$name == nms[k] & ap$region %in% regs[[k]]]), numeric(1)))
  }
  rv[, pair_key := paste(region_a, name_a, region_b, name_b, sep = "|")]
  rv <- unique(rv, by = "pair_key")
  setorder(rv, scope, -apps_a)
}
atomic_write(file.path(out_dir, "review_candidates.csv"), function(p) fwrite(rv, p))

# === 7. Precision sample + cluster log =======================================
auto_pairs <- rbindlist(res_auto)
if (nrow(cross_auto)) {
  auto_pairs <- rbind(auto_pairs, data.table(tier = "cross_region", rule = cross_auto$rule,
    region_a = el$region[cross_auto$a], name_a = el$canonical[cross_auto$a],
    region_b = el$region[cross_auto$b], name_b = el$canonical[cross_auto$b]))
}
auto_pairs <- auto_pairs[rule != "override"]
set.seed(20261214)
ps <- auto_pairs[, .SD[sample(.N, min(.N, SAMPLE_PER_RULE))], by = .(tier, rule)]
ps[, `:=`(same_entity = "", note = "")]
atomic_write(file.path(out_dir, "precision_sample.csv"), function(p) fwrite(ps, p))
lg <- rbindlist(res_log, fill = TRUE)
atomic_write(file.path(out_dir, "cluster_log.csv"), function(p) fwrite(lg, p))

# === Summary =================================================================
message("\nCrosswalk: ", nrow(xw), " (ry, name) rows")
print(xw[, .N, by = match_tier][order(-N)])
print(xw[, .N, by = cross_tier][order(-N)])
message("Auto pairs by rule:"); print(auto_pairs[, .N, by = .(tier, rule)][order(tier, -N)])
message("Review candidates by rule:"); print(rv[, .N, by = .(scope, rule)][order(scope, -N)])
message("Parent links: ", nrow(par), "   broken clusters: ", nrow(lg))
message("Outputs in ", out_dir)
