# XX_quarantine_redundant_pdfs.R — quarantine byte-identical duplicate PDFs that
# live in the SAME Region_Year of plan_pdfs/ under different names (slug-prefixed
# copies, "?mdocs-file=NNN" copies, CMS cache-busting suffixes such as "-td3s").
# Companion to XX_remove_twin_pdfs.R (which handles %20/+ twins) and
# XX_audit_plan_pdfs.R (which finds the candidates). See DUPLICATES.md.
#
# Identification: same Region_Year + same byte size, then confirmed by MD5.
# Groups whose MD5s differ are reported and skipped.
#
# Keeper, in order:
#   1. the name the scraper would create from planlinks.csv (00_scraping.R logic)
#   2. a name that is not "?mdocs-file=NNN" (uninformative)
#   3. the shortest name, then alphabetical
#
# Non-destructive: files are MOVED to _quarantine_redundant/<folder>/ (mirroring
# the stage folders) and logged in _quarantine_redundant/quarantine_manifest.csv
# (appended, never overwritten). To restore, move a file back under the same name.
# Same-stem files in plan_txts_raw, plan_txts_raw_pages, plan_txts_clean and
# parsed_files are moved too. Extracts (raw_extracted_networks etc.) are NOT
# touched; rerun stage 03+ for affected Region_Years.
#
#   DRY_RUN=1 on the command line, or DRY_RUN <- TRUE before sourcing, only reports.
#   source("code/XX_quarantine_redundant_pdfs.R")

library(dplyr)
library(stringr)

if (!exists("DRY_RUN")) DRY_RUN <- tolower(Sys.getenv("DRY_RUN", "1")) %in% c("1", "true", "t", "yes", "y")

core_dir <- "tijuanabox/core_data"
pdf_dir  <- file.path(core_dir, "plan_pdfs")
q_dir    <- file.path(core_dir, "_quarantine_redundant")

# Same logic as sanitize_filename() / manifest naming in 00_scraping.R
sanitize_filename <- function(x) {
  x <- gsub("+", " ", x, fixed = TRUE)
  x <- vapply(x, function(s) tryCatch(URLdecode(s), error = function(e) s),
              character(1), USE.NAMES = FALSE)
  gsub("[[:space:]\u00a0]", "_", x, perl = TRUE)
}
pl <- read.csv(file.path(core_dir, "planlinks.csv"), stringsAsFactors = FALSE)
pl <- pl[nzchar(trimws(pl$url)), ]
scraper_names <- paste0("Region_",
                        str_pad(str_trim(str_extract(pl$IRWM_Region, "^([^-]+)")), 2, pad = "0"),
                        "_", pl$year, "_",
                        sanitize_filename(basename(sub("\\?.*$", "", pl$url))))

# --- Candidates: same Region_Year and same size -------------------------------
files <- tibble(file = list.files(pdf_dir, pattern = "\\.pdf$")) |>
  mutate(size = file.size(file.path(pdf_dir, file)),
         region_year = str_extract(file, "^Region_[0-9A-Za-z]+_[0-9]{4}"))

cand <- files |>
  group_by(region_year, size) |>
  filter(n() > 1) |>
  ungroup() |>
  mutate(md5 = unname(tools::md5sum(file.path(pdf_dir, file))))

groups <- cand |>
  group_by(region_year, size) |>
  mutate(identical = n_distinct(md5) == 1) |>
  ungroup()

skipped <- filter(groups, !identical)
if (nrow(skipped)) {
  message("Skipping non-identical same-size group(s) (review manually):")
  message(paste0("  ", skipped$file, collapse = "\n"))
}

ranked <- groups |>
  filter(identical) |>
  mutate(in_planlinks = file %in% scraper_names,
         uninformative = str_detect(file, "\\?mdocs-file=")) |>
  group_by(region_year, size) |>
  arrange(desc(in_planlinks), uninformative, nchar(file), file, .by_group = TRUE) |>
  mutate(keeper = first(file),
         reason = case_when(
           n_distinct(in_planlinks) > 1 ~ "keeper matches planlinks.csv filename",
           n_distinct(uninformative) > 1 ~ "keeper has a descriptive name; duplicate is ?mdocs-file=NNN",
           TRUE ~ "keeper has the shortest name")) |>
  ungroup()

to_remove <- ranked |> group_by(region_year, size) |> slice(-1) |> ungroup()

# --- Files to move: the PDF plus same-stem derived files ----------------------
derived <- tibble(folder = c("plan_pdfs", "plan_txts_raw", "plan_txts_raw_pages",
                             "plan_txts_clean", "parsed_files"),
                  ext    = c("pdf", "txt", "parquet", "parquet", "parquet"))

to_move <- tidyr::crossing(to_remove, derived) |>
  mutate(src  = file.path(core_dir, folder, paste0(tools::file_path_sans_ext(file), ".", ext)),
         dest = file.path(q_dir, folder, basename(src))) |>
  filter(file.exists(src)) |>
  select(region_year, folder, duplicate = file, keeper, reason, md5, size, src, dest)

message(nrow(to_remove), " redundant PDF(s); ", nrow(to_move), " file(s) total to move:")
print(count(to_move, folder))

# --- Apply --------------------------------------------------------------------
if (DRY_RUN) {
  print(to_remove |> transmute(region_year, duplicate = str_trunc(file, 80), keeper = str_trunc(keeper, 60), reason), n = 50)
  message("\nDRY_RUN: nothing changed. Set DRY_RUN <- FALSE and re-source to apply.")
} else {
  stopifnot(!any(file.exists(to_move$dest)))   # never overwrite earlier quarantine
  for (dd in unique(dirname(to_move$dest))) dir.create(dd, recursive = TRUE, showWarnings = FALSE)
  ok <- file.rename(to_move$src, to_move$dest)
  message(sum(ok), " of ", nrow(to_move), " file(s) moved to ", q_dir)
  if (nrow(to_move) > 0) {
    manifest <- file.path(q_dir, "quarantine_manifest.csv")
    write.table(mutate(to_move, moved = ok, date = as.character(Sys.Date())),
                manifest, sep = ",", row.names = FALSE, qmethod = "double",
                col.names = !file.exists(manifest), append = file.exists(manifest))
  }
}
