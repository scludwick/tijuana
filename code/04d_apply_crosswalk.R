# 04d_apply_crosswalk.R
# Applies the entity crosswalk (04b) to the disambiguated extracts (04),
# writing resolved textnet_extract objects that step 05 builds graphs from.
#
# For each Region_Year, every edgelist source/target and nodelist entity_name
# is rewritten to its cluster's label:
#   RESOLVE_LEVEL=corpus (default)  canonical_label: the corpus-level name for
#                                   entities linked across regions, else the
#                                   region-level canonical
#   RESOLVE_LEVEL=region            region_canonical (within-region merges only)
# If two different entities would share a label within one Region_Year (rare:
# e.g. a name that is an ORG in one cluster and a place in another), they keep
# their unique ids instead.
#
# Nodelist rows that collapse onto one name are aggregated (num_appearances
# summed; type/raw name of the most-mentioned member kept), and gain:
#   pre_xwalk_name      the 04 names merged into this node ("|"-separated)
#   region_entity_id    unique within-region id ("Region_07::name")
#   corpus_entity_id    unique corpus id (use this to pool across regions)
#   parent_id           id of the parent body for subunits (same level), or NA
#   parent_label        that parent's label in this network, or NA
#   is_generic          generic referent (project, we, region, county, ...)
#   match_tier          identity / auto / override / generic / out_of_scope
# raw_entity_name is kept. Graph builders carry these as vertex attributes.
#
# Inputs:  disambiguated_extracted_networks/extract_<RY>.RDS (04)
#          entity_resolution/entity_crosswalk.csv            (04b)
# Outputs: resolved_extracted_networks/extract_<RY>.RDS, resolved_extracts.RDS
# Always rebuilds (cheap; must track the current crosswalk).
# Run from the repo root:  Rscript code/04d_apply_crosswalk.R

suppressPackageStartupMessages(library(data.table))
source("code/utils.R")

in_dir   <- "tijuanabox/core_data/disambiguated_extracted_networks"
xw_csv   <- "tijuanabox/core_data/entity_resolution/entity_crosswalk.csv"
out_dir  <- "tijuanabox/core_data/resolved_extracted_networks"
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

LEVEL <- tolower(Sys.getenv("RESOLVE_LEVEL", "corpus"))
if (!LEVEL %in% c("corpus", "region")) stop("RESOLVE_LEVEL must be corpus or region")
if (!file.exists(xw_csv)) stop(xw_csv, " not found. Run code/04b_build_entity_crosswalk.R first.")

xw <- fread(xw_csv, na.strings = c("", "NA"))
xw[, `:=`(
  id     = if (LEVEL == "corpus") corpus_entity_id else region_entity_id,
  label  = if (LEVEL == "corpus") canonical_label else region_canonical,
  parent = if (LEVEL == "corpus") parent_corpus_entity_id else parent_region_entity_id)]

files <- testing_filter(sort(list.files(in_dir, pattern = "\\.RDS$", full.names = TRUE)))
message("Applying crosswalk (level = ", LEVEL, ") to ", length(files), " extract(s)")
n_in <- n_out <- 0L

for (f in files) {
  this_ry <- sub("^extract_", "", sub("\\.RDS$", "", basename(f)))
  x  <- readRDS(f)
  m  <- xw[ry == this_ry]   # this Region_Year's rows
  if (!nrow(m)) { warning("No crosswalk rows for ", this_ry, "; copying unchanged"); }

  # label per id; ids sharing a label in this RY fall back to the id
  lab <- unique(m[, .(id, label)], by = "id")
  dup <- lab[, .N, by = label][N > 1L, label]
  lab[label %in% dup, label := id]
  m <- merge(m, lab[, .(id, new = label)], by = "id")
  map <- setNames(m$new, m$entity_name)
  relabel <- function(v) { r <- unname(map[v]); ifelse(is.na(r), v, r) }

  el <- as.data.table(x$edgelist)
  el[, `:=`(source = relabel(source), target = relabel(target))]

  nl <- as.data.table(x$nodelist)
  n_in <- n_in + nrow(nl)
  nl[, pre_xwalk_name := entity_name]
  nl[, entity_name := relabel(entity_name)]
  info <- unique(m[, .(new, region_entity_id, corpus_entity_id, parent_id = parent,
                       is_generic, match_tier)], by = "new")
  setorder(nl, entity_name, -num_appearances)
  nl <- nl[, .(entity_type = entity_type[1], raw_entity_name = raw_entity_name[1],
               num_appearances = sum(num_appearances),
               pre_xwalk_name = paste(unique(pre_xwalk_name), collapse = "|")),
           by = entity_name]
  nl <- merge(nl, info, by.x = "entity_name", by.y = "new", all.x = TRUE)
  # parent label in this network (if the parent is present here)
  id2lab <- setNames(lab$label, lab$id)
  nl[, parent_label := unname(id2lab[parent_id])]
  n_out <- n_out + nrow(nl)

  x$edgelist <- el
  x$nodelist <- nl
  atomic_saveRDS(x, file.path(out_dir, basename(f)))
}

all_out <- sort(list.files(out_dir, pattern = "\\.RDS$", full.names = TRUE))
combined <- lapply(all_out, readRDS)
names(combined) <- sub("^extract_", "", sub("\\.RDS$", "", basename(all_out)))
atomic_saveRDS(combined, "tijuanabox/core_data/resolved_extracts.RDS")
message(sprintf("Done. Nodelist rows %d -> %d (%.1f%% fewer) across %d extract(s).",
                n_in, n_out, 100 * (n_in - n_out) / max(n_in, 1L), length(files)))
