# 02_quarantine_duplicates.R — quarantine byte-identical duplicate PDFs in plan_pdfs/.
# Replaces 03a_quarantine_twins.R and 03b_quarantine_redundant.R. See docs/plan_pdf_audit.md.
#
# Finds, within one Region_Year, files with identical content (MD5) that either
#   twin          have the same normalized name (URL-decode, lowercase, non-alphanumerics
#                 collapsed): "..._Appendix%20C.pdf" vs "..._Appendix_C.pdf", "+" vs "_", or
#   renamed_copy  have the same byte size but different names (slug-prefixed copies,
#                 "?mdocs-file=NNN" copies, cache-busting suffixes such as "-td3s").
# Same-name or same-size groups whose MD5s differ are reported and skipped
# (e.g. Region_08_2007 GBA-IRWMP vs GBA_IRWMP are different documents).
#
# Keeper, in order:
#   1. the name the scraper would create from planlinks.csv (00_scraping.R logic)
#   2. a name that is not "?mdocs-file=NNN" (uninformative)
#   3. a name with no "%" or "+"
#   4. the shortest name, then one without "-", then alphabetical
#
# Non-destructive: the duplicate and its same-stem files in plan_txts_raw,
# plan_txts_raw_pages, plan_txts_clean and parsed_files are MOVED to
# _quarantine_duplicates/<folder>/ and logged in _quarantine_duplicates/quarantine_manifest.csv
# (appended, never overwritten). To restore, move a file back under the same name.
# Extracts (raw_extracted_networks etc.) are NOT touched; rerun stage 03+ for affected
# Region_Years.
#
# Dry run unless DRY_RUN is FALSE (or env DRY_RUN=0):
#   DRY_RUN <- FALSE; source("code/audit_plan_pdfs/02_quarantine_duplicates.R")

library(dplyr)
library(stringr)

source("code/audit_plan_pdfs/_helpers.R")

if (!exists("DRY_RUN")) DRY_RUN <- tolower(Sys.getenv("DRY_RUN", "1")) %in% c("1", "true", "t", "yes", "y")
q_dir <- file.path(core_dir, "_quarantine_duplicates")

# Same logic as sanitize_filename() / manifest naming in 00_scraping.R
sanitize_filename <- function(x) {
  x <- gsub("+", " ", x, fixed = TRUE)
  x <- vapply(x, function(s) tryCatch(URLdecode(s), error = function(e) s),
              character(1), USE.NAMES = FALSE)
  gsub("[[:space:]\u00a0]", "_", x, perl = TRUE)
}
scraper_names <- character()
if (file.exists(file.path(core_dir, "planlinks.csv"))) {
  pl <- read.csv(file.path(core_dir, "planlinks.csv"), stringsAsFactors = FALSE)
  pl <- pl[nzchar(trimws(pl$url)), ]
  scraper_names <- paste0("Region_",
                          str_pad(str_trim(str_extract(pl$IRWM_Region, "^([^-]+)")), 2, pad = "0"),
                          "_", pl$year, "_",
                          sanitize_filename(basename(sub("\\?.*$", "", pl$url))))
}

# --- Candidates: same Region_Year and (same normalized name or same size) -------
norm_stem <- function(x) {
  x |> URLdecode() |> tools::file_path_sans_ext() |> str_to_lower() |>
    str_replace_all("[^a-z0-9]+", "_") |> str_remove_all("^_|_$")
}

files <- tibble(file = list.files(pdf_dir, pattern = "\\.pdf$", ignore.case = TRUE)) |>
  mutate(size = file.size(file.path(pdf_dir, file)),
         region_year = str_extract(file, "^Region_[0-9A-Za-z]+_+[0-9]{4}"),
         stem = vapply(file, norm_stem, ""))

cand <- files |>
  group_by(region_year, stem) |> mutate(same_stem = n() > 1) |> ungroup() |>
  group_by(region_year, size) |> mutate(same_size = n() > 1) |> ungroup() |>
  filter(same_stem | same_size) |>
  mutate(md5 = unname(tools::md5sum(file.path(pdf_dir, file))))

# Non-identical groups: report only
skipped <- cand |>
  filter(same_stem) |>
  group_by(region_year, stem) |> filter(n_distinct(md5) > 1) |> ungroup()
if (nrow(skipped)) {
  message("Skipping non-identical same-name group(s) (review manually):")
  message(paste0("  ", skipped$file, collapse = "\n"))
}

# --- Identical groups: pick a keeper -------------------------------------------
ranked <- cand |>
  group_by(region_year, md5) |>
  filter(n() > 1) |>
  mutate(type = if (n_distinct(stem) == 1) "twin" else "renamed_copy") |>
  mutate(in_planlinks  = file %in% scraper_names,
         uninformative = str_detect(file, "\\?mdocs-file="),
         encoded       = str_detect(file, "[%+]"),
         hyphen        = str_detect(file, "-")) |>
  arrange(desc(in_planlinks), uninformative, encoded, nchar(file), hyphen, file, .by_group = TRUE) |>
  mutate(keeper = first(file),
         reason = case_when(
           first(in_planlinks) & !in_planlinks   ~ "keeper matches planlinks.csv filename",
           !first(uninformative) & uninformative ~ "duplicate is ?mdocs-file=NNN; keeper has a descriptive name",
           !first(encoded) & encoded             ~ "duplicate has % or +; keeper does not",
           TRUE                                  ~ "keeper has the shortest name (or no hyphen)")) |>
  ungroup()

to_remove <- ranked |> group_by(region_year, md5) |> slice(-1) |> ungroup()

# --- Files to move: the PDF plus same-stem derived files ------------------------
to_move <- derived_paths(to_remove$file) |>
  inner_join(select(to_remove, pdf = file, region_year, type, keeper, reason, md5, size), by = "pdf") |>
  mutate(dest = file.path(q_dir, folder, basename(path)))

message(nrow(to_remove), " duplicate PDF(s) (",
        sum(to_remove$type == "twin"), " twin, ", sum(to_remove$type == "renamed_copy"),
        " renamed copy); ", nrow(to_move), " file(s) to move:")
print(count(to_move, folder))

# --- Apply ----------------------------------------------------------------------
if (DRY_RUN) {
  print(to_remove |> transmute(region_year, type, duplicate = str_trunc(file, 70),
                               keeper = str_trunc(keeper, 50), reason), n = 60)
  message("\nDRY_RUN: nothing changed. Set DRY_RUN <- FALSE and re-source to apply.")
} else {
  stopifnot(!any(file.exists(to_move$dest)))   # never overwrite earlier quarantine
  for (dd in unique(dirname(to_move$dest))) dir.create(dd, recursive = TRUE, showWarnings = FALSE)
  ok <- file.rename(to_move$path, to_move$dest)
  message(sum(ok), " of ", nrow(to_move), " file(s) moved to ", q_dir)
  append_csv(transmute(to_move, region_year, type, folder, duplicate = pdf, keeper, reason,
                       md5, size, from = path, to = dest, moved = ok,
                       date = as.character(Sys.Date())),
             file.path(q_dir, "quarantine_manifest.csv"))
}
