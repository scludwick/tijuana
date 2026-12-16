# audit_pipeline.R
# Per-Region_Year retention audit across the pipeline. tijuana fans many
# source PDFs into one Region_Year at the extract stage, so the early stages
# (PDFs, clean text) are measured per PDF and aggregated up to Region_Year,
# while the extract / disambig / graph stages are already per Region_Year.
#
# Columns:
#   n_pdfs          source PDFs belonging to the Region_Year
#   pdf_pages       sum of source-PDF page counts (pdftools::pdf_info)
#   ocr_pages       pages whose text came from OCR (step 01 source ocr*)
#   ocr_rejected    pages OCR'd but discarded as junk (tables, charts)
#   skipped_pages   empty pages not OCR'd: blank, figure/map/photo, or OCR off
#   clean_rows      sum of clean-parquet rows (pages carried into cleaning)
#   clean_nonblank  sum of clean-parquet rows whose text is not blank
#   extract_nodes   nrow(raw extract $nodelist)
#   extract_edges   nrow(raw extract $edgelist)
#   disambig_nodes  nrow(disambiguated $nodelist)
#   resolved_nodes  nrow(resolved $nodelist) after the 04b crosswalk (04d)
#   graph_nodes     igraph::vcount(multiplex)
#   graph_edges     igraph::ecount(multiplex)
#   status          ok / missing_<stage>
#
# Deviation from the kings audit: kings counts raw-TSV newlines for raw_rows
# because its TSV strips in-cell newlines (1 line per page). tijuana's TSV
# preserves in-cell newlines, so a newline count would overcount; clean_rows
# (one row per page, read via arrow) is the reliable analogue and is used here.
#
# Adapted from kings core_code step_audit_pipeline.R.
# Run from the repo root:  Rscript code/06_audit_pipeline.R

suppressPackageStartupMessages({
  library(data.table)
  library(stringr)
  library(arrow)
  library(igraph)
  library(pdftools)
})

source("code/utils.R")   # region_year_key(), atomic_write()

pdf_dir       <- "tijuanabox/core_data/plan_pdfs"
raw_pages_dir <- "tijuanabox/core_data/plan_txts_raw_pages"
clean_dir     <- "tijuanabox/core_data/plan_txts_clean"
extract_dir   <- "tijuanabox/core_data/raw_extracted_networks"
disambig_dir  <- "tijuanabox/core_data/disambiguated_extracted_networks"
resolved_dir  <- "tijuanabox/core_data/resolved_extracted_networks"
er_dir        <- "tijuanabox/core_data/entity_resolution"
multiplex_dir <- "tijuanabox/core_data/igraph_objects/multiplex"
out_csv       <- "output/pipeline_audit.csv"

list_or_empty <- function(d, pat) {
  if (dir.exists(d)) list.files(d, pattern = pat, full.names = TRUE) else character(0)
}
# extract_<Region_Year>.RDS -> Region_Year
extract_ry <- function(f) sub("^extract_", "", str_remove(basename(f), "\\.RDS$"))

cat("=== TIJUANA PIPELINE AUDIT ===\n\n")

# 1. Source PDFs: page counts, aggregated to Region_Year ---------------------
pdf_files <- list_or_empty(pdf_dir, "\\.[Pp][Dd][Ff]$")
cat(sprintf("Source PDFs:   %d\n", length(pdf_files)))
pdf_dt <- if (length(pdf_files)) rbindlist(lapply(pdf_files, function(f) {
  info <- tryCatch(pdftools::pdf_info(f), error = function(e) NULL)
  data.table(Region_Year = region_year_key(f),
             pdf_pages = if (is.null(info)) NA_integer_ else as.integer(info$pages))
})) else data.table(Region_Year = character(0), pdf_pages = integer(0))
pdf_agg <- pdf_dt[!is.na(Region_Year),
                  .(n_pdfs = .N, pdf_pages = sum(pdf_pages, na.rm = TRUE)),
                  by = Region_Year]

# 1b. Raw pages: how step 01 got each page's text, aggregated to Region_Year
raw_files <- list_or_empty(raw_pages_dir, "\\.parquet$")
raw_dt <- if (length(raw_files)) rbindlist(lapply(raw_files, function(f) {
  src <- tryCatch(arrow::read_parquet(f, col_select = "source")$source,
                  error = function(e) NULL)   # NULL: missing or pre-OCR output
  data.table(Region_Year   = region_year_key(f),
             ocr_pages     = if (is.null(src)) NA_integer_ else sum(src %in% c("ocr", "ocr_garbled")),
             ocr_rejected  = if (is.null(src)) NA_integer_ else sum(src == "ocr_rejected"),
             skipped_pages = if (is.null(src)) NA_integer_ else sum(src %in% c("blank", "figure", "no_ocr")))
})) else data.table(Region_Year = character(0))
raw_agg <- if (nrow(raw_dt)) raw_dt[!is.na(Region_Year),
                  lapply(.SD, sum),   # NA if any PDF predates the source column
                  by = Region_Year,
                  .SDcols = c("ocr_pages", "ocr_rejected", "skipped_pages")] else raw_dt

# 2. Clean parquet: rows + non-blank rows, aggregated to Region_Year ---------
clean_files <- list_or_empty(clean_dir, "\\.parquet$")
cat(sprintf("Clean parquet: %d\n", length(clean_files)))
clean_dt <- if (length(clean_files)) rbindlist(lapply(clean_files, function(f) {
  df <- tryCatch(arrow::read_parquet(f, col_select = "text"), error = function(e) NULL)
  data.table(
    Region_Year    = region_year_key(f),
    clean_rows     = if (is.null(df)) NA_integer_ else nrow(df),
    clean_nonblank = if (is.null(df)) NA_integer_
                     else sum(!is.na(df$text) & nchar(trimws(df$text)) > 0L))
})) else data.table(Region_Year = character(0))
clean_agg <- clean_dt[!is.na(Region_Year),
                      .(clean_rows = sum(clean_rows, na.rm = TRUE),
                        clean_nonblank = sum(clean_nonblank, na.rm = TRUE)),
                      by = Region_Year]

# 3. Raw extracts (per Region_Year) -----------------------------------------
extract_files <- list_or_empty(extract_dir, "\\.RDS$")
cat(sprintf("Raw extracts:  %d\n", length(extract_files)))
extract_dt <- if (length(extract_files)) rbindlist(lapply(extract_files, function(f) {
  obj <- tryCatch(readRDS(f), error = function(e) NULL)
  data.table(Region_Year   = extract_ry(f),
             extract_nodes = if (is.null(obj)) NA_integer_ else nrow(obj$nodelist),
             extract_edges = if (is.null(obj)) NA_integer_ else nrow(obj$edgelist))
})) else data.table(Region_Year = character(0))

# 4. Disambiguated extracts (per Region_Year) -------------------------------
disambig_files <- list_or_empty(disambig_dir, "\\.RDS$")
cat(sprintf("Disambig:      %d\n", length(disambig_files)))
disambig_dt <- if (length(disambig_files)) rbindlist(lapply(disambig_files, function(f) {
  obj <- tryCatch(readRDS(f), error = function(e) NULL)
  data.table(Region_Year    = extract_ry(f),
             disambig_nodes = if (is.null(obj)) NA_integer_ else nrow(obj$nodelist))
})) else data.table(Region_Year = character(0))

# 4b. Resolved extracts (per Region_Year, after the crosswalk) --------------
resolved_files <- list_or_empty(resolved_dir, "\\.RDS$")
cat(sprintf("Resolved:      %d\n", length(resolved_files)))
resolved_dt <- if (length(resolved_files)) rbindlist(lapply(resolved_files, function(f) {
  obj <- tryCatch(readRDS(f), error = function(e) NULL)
  data.table(Region_Year    = extract_ry(f),
             resolved_nodes = if (is.null(obj)) NA_integer_ else nrow(obj$nodelist))
})) else data.table(Region_Year = character(0))

# 5. Multiplex graphs (per Region_Year) -------------------------------------
graph_files <- list_or_empty(multiplex_dir, "\\.RDS$")
cat(sprintf("Multiplex:     %d\n\n", length(graph_files)))
graph_dt <- if (length(graph_files)) rbindlist(lapply(graph_files, function(f) {
  g <- tryCatch(readRDS(f), error = function(e) NULL)
  data.table(Region_Year = extract_ry(f),
             graph_nodes = if (is.null(g)) NA_integer_ else igraph::vcount(g),
             graph_edges = if (is.null(g)) NA_integer_ else igraph::ecount(g))
})) else data.table(Region_Year = character(0))

# Join (full outer across all stages) ---------------------------------------
merge_all <- function(x, y) merge(x, y, by = "Region_Year", all = TRUE)
audit <- Reduce(merge_all, list(pdf_agg, raw_agg, clean_agg, extract_dt, disambig_dt,
                                resolved_dt, graph_dt))
setorder(audit, Region_Year)

audit[, status := fifelse(is.na(pdf_pages),      "missing_pdf",
                  fifelse(is.na(clean_nonblank), "missing_clean",
                  fifelse(is.na(extract_nodes),  "missing_extract",
                  fifelse(is.na(disambig_nodes), "missing_disambig",
                  fifelse(is.na(resolved_nodes), "missing_resolved",
                  fifelse(is.na(graph_nodes),    "missing_graph", "ok"))))))]

cat("File status summary:\n")
print(audit[, .(n = .N), by = status])

# Entity-resolution summary (corpus-wide, from 04b / 04c) --------------------
xw_csv <- file.path(er_dir, "entity_crosswalk.csv")
if (file.exists(xw_csv)) {
  xw <- fread(xw_csv, select = c("match_tier", "cross_tier", "match_rule"))
  cat("\nCrosswalk (ry, name) rows by match tier:\n"); print(xw[, .N, by = match_tier][order(-N)])
  cat("By cross-region tier:\n");                     print(xw[, .N, by = cross_tier][order(-N)])
}
rc_csv <- file.path(er_dir, "review_candidates.csv")
if (file.exists(rc_csv)) {
  rc <- fread(rc_csv)
  sc_csv <- file.path(er_dir, "llm_screen.csv")
  screened <- if (file.exists(sc_csv)) sum(rc$pair_key %in% fread(sc_csv)$pair_key) else 0L
  cat(sprintf("Review candidates: %d (%d screened by Claude, %d pending)\n",
              nrow(rc), screened, nrow(rc) - screened))
}
q_csv <- file.path(er_dir, "human_review_queue.csv")
if (file.exists(q_csv)) {
  q <- fread(q_csv, colClasses = "character")
  cat(sprintf("Human review queue: %d row(s), %d still undecided\n",
              nrow(q), sum(!nzchar(q$human_decision))))
}

dir.create(dirname(out_csv), recursive = TRUE, showWarnings = FALSE)
atomic_write(out_csv, function(p) write.csv(audit, p, row.names = FALSE))
cat(sprintf("\nWrote audit summary to %s\n", out_csv))
