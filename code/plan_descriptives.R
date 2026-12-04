# plan_descriptives.R — descriptive coverage of the plan corpus by region.
# For each region: number of plan years, which years, number of source PDFs,
# and total pages (summed across all PDFs in each region-year).
#
# Pages are counted from the step 01 output (plan_txts_raw/*.txt, a TSV with
# one row per page), so run step 01 first. Standalone: not part of
# run_pipeline.sh. Run from the repo root:
#
#   Rscript code/plan_descriptives.R
#
# Outputs (output/plan_descriptives/):
#   plan_pages_by_file.csv         one row per PDF (region, year, pages)
#   plan_coverage_by_region_year.csv  one row per region-year
#   plan_coverage_by_region.csv    one row per region
#   plan_coverage_by_region.md     readable summary
#
# Page counts are PDF pages, so they are approximate measures of plan length;
# a document included both whole and in parts would be double-counted.

suppressPackageStartupMessages({
  library(dplyr)
  library(readr)
  library(stringr)
  library(purrr)
  library(knitr)
})

PDF_DIR  <- "tijuanabox/core_data/plan_pdfs"
TXT_DIR  <- "tijuanabox/core_data/plan_txts_raw"
LINKS    <- "tijuanabox/core_data/planlinks.csv"   # optional: region names
OUT_DIR  <- "output/plan_descriptives"
dir.create(OUT_DIR, showWarnings = FALSE, recursive = TRUE)

# === Pages per file ==========================================================
pdfs <- list.files(PDF_DIR, pattern = "\\.pdf$", ignore.case = TRUE)
stems <- str_remove(pdfs, "\\.pdf$")
txts <- file.path(TXT_DIR, paste0(stems, ".txt"))
has_txt <- file.exists(txts)
if (any(!has_txt)) {
  message(sum(!has_txt), " PDF(s) have no step 01 txt and are excluded:\n  ",
          paste(stems[!has_txt], collapse = "\n  "))
}

count_pages <- function(path) {
  nrow(read_tsv(path, col_types = cols(.default = "c"), quote = "\"",
                progress = FALSE))
}

# Region and year come from names like Region_10B_2005_<slug>; legacy
# Region_X__YYYY (double underscore) is also accepted.
files <- tibble(stem = stems[has_txt], path = txts[has_txt]) |>
  mutate(
    key    = str_replace(stem, "^(Region_[^_]+)__([0-9]{4})", "\\1_\\2"),
    region = str_match(key, "^Region_([^_]+)_[0-9]{4}")[, 2],
    year   = str_match(key, "^Region_[^_]+_([0-9]{4})")[, 2],
    pages  = map_int(path, count_pages)
  ) |>
  select(-key, -path)

if (anyNA(files$region) || anyNA(files$year)) {
  warning("Could not parse region/year from: ",
          paste(files$stem[is.na(files$region) | is.na(files$year)], collapse = ", "))
}

# === Aggregates ==============================================================
by_region_year <- files |>
  summarise(n_files = n(), pages = sum(pages), .by = c(region, year)) |>
  arrange(region, year)

region_order <- function(x) order(as.integer(str_extract(x, "^[0-9]+")), x)

by_region <- by_region_year |>
  summarise(
    n_years       = n(),
    years         = paste(year, collapse = ", "),
    n_files       = sum(n_files),
    total_pages   = sum(pages),
    pages_by_year = paste0(year, ": ", format(pages, big.mark = ","), collapse = "; "),
    .by = region
  ) |>
  arrange(region_order(region))

# Optional region names (first column of planlinks.csv, e.g. "06 - CABY")
region_names <- tryCatch({
  read_csv(LINKS, show_col_types = FALSE) |>
    transmute(
      region      = str_extract(.data[[1]], "^[0-9]+[A-Za-z]?"),
      region_name = str_squish(str_remove(.data[[1]], "^[0-9]+[A-Za-z]?\\s*-\\s*"))
    ) |>
    mutate(region = ifelse(str_detect(region, "^[0-9]+$"), sprintf("%02d", as.integer(region)), region)) |>
    distinct(region, .keep_all = TRUE)
}, error = function(e) {
  message("Region names not added (", conditionMessage(e), ")")
  tibble(region = character(), region_name = character())
})
by_region <- by_region |>
  left_join(region_names, by = "region") |>
  relocate(region_name, .after = region)

# === Write ===================================================================
write_csv(files, file.path(OUT_DIR, "plan_pages_by_file.csv"))
write_csv(by_region_year, file.path(OUT_DIR, "plan_coverage_by_region_year.csv"))
write_csv(by_region, file.path(OUT_DIR, "plan_coverage_by_region.csv"))

tab <- by_region |>
  transmute(
    Region = region,
    Name = region_name,
    `Plan years (n)` = n_years,
    `Plan years` = years,
    `Source PDFs` = n_files,
    `Total pages` = format(total_pages, big.mark = ","),
    `Pages per plan-year` = pages_by_year
  )
if (all(is.na(tab$Name))) tab$Name <- NULL

md <- c(
  "# Plan coverage by region", "",
  paste0("Generated ", Sys.Date(), " by `code/plan_descriptives.R` from `plan_txts_raw/`."), "",
  paste0("- Regions: ", nrow(by_region)),
  paste0("- Region-year plans: ", nrow(by_region_year), "; source PDFs: ", nrow(files)),
  paste0("- Total pages: ", format(sum(files$pages), big.mark = ",")), "",
  "A plan here is a region-year, which can span many PDFs (chapters and appendices). Page counts are approximate; a document included both whole and in parts would be double-counted.", "",
  kable(tab, format = "pipe"), ""
)
writeLines(md, file.path(OUT_DIR, "plan_coverage_by_region.md"))

message("Wrote ", OUT_DIR, "/: ", nrow(files), " files, ",
        nrow(by_region_year), " region-years, ", nrow(by_region), " regions, ",
        format(sum(files$pages), big.mark = ","), " pages.")
