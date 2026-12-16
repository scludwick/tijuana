# entity_matching.R — candidate generation and clustering for the entity
# crosswalk (step 04b). Sourced, not run. Kept apart from 04b so the fixture
# test (code/tests/test_entity_matching.R) exercises the same functions the
# pipeline uses. Token/key/blocking primitives live in code/utils.R.
#
# Ground rules (see utils.R "Entity matching"): precision over recall, and
# nominal evidence only. Every rule below is a statement about the *strings*.
#
# Rule tiers produced by generate_pairs():
#   auto    key          same merge key (case, punctuation, possessive, "the",
#                        dangling function words, safe abbreviations)
#           spacing      same letters, different spacing ("groundwater" /
#                        "ground_water")
#           dict_anchor  both are surface forms of one curated-dictionary row
#           typo         one token differs by a small edit; the rare spelling
#                        is not a known word, the common one is
#           gpe_form     "county_of_x" = "x_county" (also city/town)
#   parent  subunit      child = parent + org-unit suffix, or
#                        "<unit>_of_<parent>"  -> parent link, never a merge
#   review  word_order   same content tokens, different order
#           plural       same name up to plural forms
#           edit_distance  small edit, but not a confident typo
#           truncation   parent lacks a final org head noun the child has
#           elaboration  child = distinctive ORG parent + up to 3 tokens
#           jurisdiction_prefix  "california_X" / "us_X" vs "X"
# Every pair must pass hard_block() (identifier tokens, direction words,
# type family) or it is dropped.

suppressPackageStartupMessages({
  library(data.table)
  library(igraph)
})

AUTO_RULES   <- c("key", "spacing", "dict_anchor", "typo", "gpe_form")
REVIEW_RULES <- c("word_order", "plural", "edit_distance", "truncation",
                  "elaboration", "jurisdiction_prefix")
.JURIS_PREFIX_RE <- "^(state_of_california|california|united_states|us)_"

# --- Dictionary index -------------------------------------------------------
# One row per (surface key, dictionary row). A key that belongs to rows with
# different canonical keys is ambiguous and dropped. Single-token surfaces of
# <= 5 characters (acronyms) are not used as anchors: acronyms are resolved
# per plan in step 04, where the plan's own text can settle them.
build_dict_index <- function(keys = DICT_KEYS) {
  rows <- rbindlist(lapply(keys, function(k) {
    d <- read.csv(dict_path(k), stringsAsFactors = FALSE)
    if ("all_names" %in% names(d)) {
      parts <- strsplit(d$all_names, "|", fixed = TRUE)
      data.table(row_id = rep(paste0(k, ":", seq_along(parts)), lengths(parts)),
                 canon  = rep(vapply(parts, `[`, "", 1L), lengths(parts)),
                 surface = unlist(parts))
    } else {
      data.table(row_id  = paste0(k, ":", c(d$Agency, d$Agency)),
                 canon   = c(d$Agency, d$Agency),
                 surface = c(d$Agency, d$Abbr))
    }
  }))
  rows <- rows[!is.na(surface) & nzchar(trimws(surface))]
  rows[, key := normalize_name_key(to_concat(trimws(surface)))]
  rows[, canon_key := normalize_name_key(to_concat(trimws(canon)))]
  # an agency's own name is not an anchor for its GSA (see build_global_dict)
  rows <- rows[!is_gsa_member_alias(key, canon_key)]
  rows <- unique(rows[nzchar(key)], by = c("key", "canon_key"))
  # one anchor id per canonical key (the same agency can sit in several rows)
  rows[, anchor_id := canon_key]
  amb <- rows[, .(n = uniqueN(anchor_id)), by = key][n > 1L, key]
  rows <- rows[!key %in% amb]
  short <- !grepl("_", rows$key) & nchar(rows$key) <= 5L
  rows <- rows[!short]
  # tokens from every dictionary surface: the "known place/name" lexicon
  toks <- unique(unlist(name_tokens(normalize_name_key(to_concat(
    unique(c(rows$surface, rows$canon)))))))
  list(index = unique(rows[, .(key, anchor_id, canon_key)], by = "key"),
       tokens = toks)
}

# --- Name table -------------------------------------------------------------
# nm: data.table(name, family, apps [, ...]). Adds key, toks, generic,
# anchor_id, anchor_canon_key, distinctive.
prepare_names <- function(nm, wk, dict) {
  nm <- copy(nm)
  nm[, key := normalize_name_key(name)]
  nm[, toks := name_tokens(key)]
  nm[, generic := is_generic_name(key, dict_keys = dict$index$key)]
  m <- match(nm$key, dict$index$key)
  nm[, anchor_id := dict$index$anchor_id[m]]
  # an anchor only counts if the name passes the hard blocks against the
  # dictionary's canonical spelling (no extra direction / identifier tokens)
  ok <- vapply(seq_len(nrow(nm)), function(i) {
    if (is.na(nm$anchor_id[i])) return(FALSE)
    is.na(hard_block(nm$toks[[i]], name_tokens(nm$anchor_id[i])[[1]]))
  }, logical(1))
  nm[!ok, anchor_id := NA_character_]
  nm[, distinctive := !is.na(anchor_id) |
       vapply(toks, function(t) any(is_distinctive_token(t, wk)), logical(1))]
  nm[]
}

# --- Pair generation --------------------------------------------------------
.pairs_within_groups <- function(idx, grp, max_group = 400L) {
  dt <- data.table(i = idx, g = grp)[!is.na(g)]
  dt <- dt[, if (.N > 1L && .N <= max_group) .SD, by = g]
  if (!nrow(dt)) return(data.table(i = integer(0), j = integer(0)))
  p <- dt[dt, on = "g", allow.cartesian = TRUE, nomatch = 0L][i < i.i]
  unique(p[, .(i, j = i.i)])
}

.singular <- function(t) {
  t <- sub("ies$", "y", t)
  ifelse(nchar(t) > 3L & grepl("s$", t) & !grepl("(ss|us|is)$", t),
         sub("s$", "", t), t)
}

# Returns data.table(a, b, rule, tier) where a/b index rows of `nm`. For
# rule "subunit" the parent is `a` and the child `b`. typo pairs carry
# which side is the typo in `typo`. `allow_typo_auto = FALSE` demotes typo
# pairs to review (used for cross-region matching).
generate_pairs <- function(nm, wk, allow_typo_auto = TRUE) {
  live <- which(!nm$generic & nzchar(nm$key))
  out  <- list()
  add  <- function(p, rule) {
    if (nrow(p)) out[[length(out) + 1L]] <<- p[, rule := rule]
  }
  keys <- nm$key

  # auto: same key / same despaced key / same dictionary anchor
  add(.pairs_within_groups(live, keys[live]), "key")
  add(.pairs_within_groups(live, gsub("_", "", keys[live], fixed = TRUE)), "spacing")
  add(.pairs_within_groups(live, nm$anchor_id[live]), "dict_anchor")

  # one-token edits, via masked keys (each name once per non-id position)
  mk <- rbindlist(lapply(live, function(i) {
    t <- nm$toks[[i]]
    pos <- which(!is_id_token(t) & nchar(t) >= 4L)
    if (!length(pos)) return(NULL)
    data.table(i = i, pos = pos, mask = vapply(pos, function(p) {
      t2 <- t; t2[p] <- "*"; paste(t2, collapse = "_") }, ""))
  }))
  if (nrow(mk)) {
    ep <- .pairs_within_groups(mk$i, mk$mask)
    ep <- ep[keys[i] != keys[j]]
    if (nrow(ep)) {
      res <- rbindlist(lapply(seq_len(nrow(ep)), function(r) {
        a <- ep$i[r]; b <- ep$j[r]
        ta <- nm$toks[[a]]; tb <- nm$toks[[b]]
        d <- which(ta != tb)
        if (length(d) != 1L) return(NULL)
        x <- ta[d]; y <- tb[d]
        if (.singular(x) == .singular(y)) return(NULL)   # plural route
        lev <- utils::adist(x, y)[1, 1]
        if (lev > if (min(nchar(x), nchar(y)) < 7L) 1L else 2L) return(NULL)
        side <- typo_side(ta, tb, nm$apps[a], nm$apps[b], wk)
        if (!is.na(side)) return(data.table(i = a, j = b, typo = side,
                                            rule = if (allow_typo_auto) "typo" else "edit_distance"))
        # both spellings are real words or known places: different names
        if (is_known_word(x, wk) && is_known_word(y, wk)) return(NULL)
        data.table(i = a, j = b, typo = NA_character_, rule = "edit_distance")
      }))
      if (nrow(res)) out[[length(out) + 1L]] <- res
    }
  }

  # "county_of_x" / "x_county" (and city/town): one name in two standard forms
  gform <- vapply(keys, function(k) {
    m <- regmatches(k, regexec("^(county|city|town)_of_([a-z0-9_]+)$", k))[[1]]
    if (length(m)) return(paste0(m[3], "_", m[2]))
    k
  }, "", USE.NAMES = FALSE)
  gp <- .pairs_within_groups(live, gform[live])
  add(gp[keys[i] != keys[j]], "gpe_form")

  # word order: same multiset of content tokens
  bag <- vapply(nm$toks, function(t)
    paste(sort(t[!t %in% .MATCH_FUNCTION_WORDS]), collapse = "_"), "")
  wo <- .pairs_within_groups(live, bag[live], max_group = 50L)
  add(wo[keys[i] != keys[j]], "word_order")

  # plural: same name once every token is singularized
  sg <- vapply(nm$toks, function(t) paste(.singular(t), collapse = "_"), "")
  pl <- .pairs_within_groups(live, sg[live], max_group = 50L)
  add(pl[keys[i] != keys[j] & bag[i] != bag[j]], "plural")

  # prefix relations: subunit (parent link) / truncation / elaboration
  key_idx <- split(live, keys[live])
  org_heads <- HEAD_WORD_SPACY_LABELS$ORG
  pre <- rbindlist(lapply(live, function(c) {
    t <- nm$toks[[c]]; k <- length(t)
    if (k < 3L) return(NULL)
    rbindlist(lapply(2:(k - 1L), function(j) {
      p <- key_idx[[paste(t[1:j], collapse = "_")]]
      if (is.null(p)) return(NULL)
      data.table(i = p, j = c, extra = paste(t[(j + 1L):k], collapse = "_"))
    }))
  }))
  if (nrow(pre)) {
    pa <- pre$i; pc <- pre$j; pex <- pre$extra
    rule <- vapply(seq_along(pa), function(r) {
      a <- pa[r]; ex <- strsplit(pex[r], "_", fixed = TRUE)[[1]]
      pt <- nm$toks[[a]]
      parent_ok <- nm$family[a] %in% "ORG" && nm$family[pc[r]] %in% "ORG" &&
        sum(!pt %in% .MATCH_FUNCTION_WORDS) >= 2L && nm$distinctive[a]
      parent_org_head <- pt[length(pt)] %in% org_heads
      # "X Public Works" + "Department" restates the parent, it is not a
      # sub-body: review rather than parent link
      if (parent_ok && length(ex) == 1L && ex %in% c("department", "division") &&
          !parent_org_head) return("elaboration")
      if (parent_ok && is_subunit_extra(ex)) return("subunit")
      if (length(ex) == 1L && ex %in% org_heads && !parent_org_head)
        return("truncation")
      # elaborations only of names that are themselves organizations by
      # their head noun ("placer_county" + "water_agency" is another body)
      if (parent_ok && parent_org_head && length(ex) <= 3L) return("elaboration")
      NA_character_
    }, "")
    pre <- data.table(i = pa, j = pc, rule = rule)[!is.na(rule)]
    if (nrow(pre)) out[[length(out) + 1L]] <- pre
  }

  # "<unit>_of_<parent>" subunits and "california_X" / "us_X" variants
  re_unit <- subunit_of_prefix_re()
  sfx <- rbindlist(lapply(live, function(c) {
    k <- keys[c]
    if (grepl(re_unit, k)) {
      p <- key_idx[[sub(re_unit, "", k)]]
      if (!is.null(p) && nm$family[p[1]] %in% "ORG" && nm$distinctive[p[1]])
        return(data.table(i = p, j = c, rule = "subunit"))
    }
    if (grepl(.JURIS_PREFIX_RE, k)) {
      p <- key_idx[[sub(.JURIS_PREFIX_RE, "", k)]]
      if (!is.null(p)) return(data.table(i = p, j = c, rule = "jurisdiction_prefix"))
    }
    NULL
  }))
  if (nrow(sfx)) out[[length(out) + 1L]] <- sfx

  if (!length(out)) return(data.table(a = integer(0), b = integer(0),
                                      rule = character(0), tier = character(0),
                                      typo = character(0)))
  p <- rbindlist(out, fill = TRUE)
  if (!"typo" %in% names(p)) p[, typo := NA_character_]
  setnames(p, c("i", "j"), c("a", "b"))
  # hard blocks (identifier tokens, direction words, type family)
  blk <- vapply(seq_len(nrow(p)), function(r)
    hard_block(nm$toks[[p$a[r]]], nm$toks[[p$b[r]]],
               nm$family[p$a[r]], nm$family[p$b[r]]), "")
  # subunit/truncation/elaboration add tokens by design; only the added
  # tokens may not be identifiers or direction words, which hard_block checks
  p <- p[is.na(blk)]
  p[, tier := fifelse(rule %in% AUTO_RULES, "auto",
               fifelse(rule == "subunit", "parent", "review"))]
  # keep one row per unordered pair, strongest tier first
  p[, `:=`(lo = pmin(a, b), hi = pmax(a, b))]
  p[, ord := match(tier, c("auto", "parent", "review"))]
  setorder(p, lo, hi, ord)
  p <- unique(p, by = c("lo", "hi"))
  p[, c("lo", "hi", "ord") := NULL]
  p[]
}

# --- Clustering -------------------------------------------------------------
# Connected components over merge edges, with sanity checks so chaining can
# never produce an implausible cluster:
#   - two different dictionary anchors in one cluster,
#   - a no_merge pair in one cluster,
#   - more than max_size members,
#   - whatever extra_check(members) reports (a reason string, or NA).
# A failing cluster is rebuilt from `key` edges only (near-identity); if it
# still fails, its members become singletons. Returns list(cluster = integer
# vector over rows of nm, log = data.table of broken clusters).
cluster_names <- function(nm, edges, no_merge = NULL, max_size = 25L,
                          extra_check = NULL) {
  n <- nrow(nm)
  comp_of <- function(e, members) {
    g <- igraph::make_empty_graph(n = length(members), directed = FALSE)
    if (nrow(e)) {
      ia <- match(e$a, members); ib <- match(e$b, members)
      ok <- !is.na(ia) & !is.na(ib)
      if (any(ok)) g <- igraph::add_edges(g, as.vector(rbind(ia[ok], ib[ok])))
    }
    igraph::components(g)$membership
  }
  bad <- function(members) {
    an <- unique(na.omit(nm$anchor_id[members]))
    if (length(an) > 1L) return("multiple_anchors")
    if (length(members) > max_size) return("too_large")
    if (!is.null(no_merge) && nrow(no_merge)) {
      if (any(no_merge$a %in% members & no_merge$b %in% members)) return("no_merge")
    }
    if (!is.null(extra_check)) return(extra_check(members))
    NA_character_
  }
  if (!is.null(no_merge) && nrow(no_merge) && nrow(edges)) {
    drop <- (paste(edges$a, edges$b) %in% paste(no_merge$a, no_merge$b)) |
            (paste(edges$b, edges$a) %in% paste(no_merge$a, no_merge$b))
    edges <- edges[!drop]
  }
  memb <- comp_of(edges, seq_len(n))
  cl <- memb; next_id <- max(c(0L, memb)) + 1L
  log <- list()
  for (cid in unique(memb[duplicated(memb)])) {
    members <- which(memb == cid)
    why <- bad(members)
    if (is.na(why)) next
    sub_e <- edges[rule %in% c("key", "cross_key") & a %in% members & b %in% members]
    sub_m <- comp_of(sub_e, members)
    ok_sub <- all(vapply(unique(sub_m), function(s) is.na(bad(members[sub_m == s])), logical(1)))
    if (!ok_sub) sub_m <- seq_along(members)
    for (s in unique(sub_m)) { cl[members[sub_m == s]] <- next_id; next_id <- next_id + 1L }
    log[[length(log) + 1L]] <- data.table(reason = why, n = length(members),
      fallback = if (ok_sub) "key_only" else "singletons",
      members = paste(head(nm$name[members], 12), collapse = " | "))
  }
  list(cluster = match(cl, unique(cl)), log = rbindlist(log))
}

# Canonical label per cluster: the member spelled like its dictionary
# canonical, else the most-used member (ties: shortest, then alphabetical).
pick_canonical <- function(nm, cluster) {
  dt <- data.table(r = seq_len(nrow(nm)), cl = cluster, name = nm$name,
                   apps = nm$apps, nkey = nm$key, anchor = nm$anchor_id)
  dt[, is_canon := !is.na(anchor) & nkey == anchor]
  setorder(dt, cl, -is_canon, -apps, name)
  dt[, nch := nchar(name)]
  first <- dt[, .SD[order(-is_canon, -apps, nch, name)][1L], by = cl]
  first$name[match(cluster, first$cl)]
}
