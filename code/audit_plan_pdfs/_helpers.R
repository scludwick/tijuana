# _helpers.R — shared setup for the plan-PDF audit scripts (sourced, not run).
#
# core_dir can be set before sourcing (e.g. to a scratch copy for testing).

if (!exists("core_dir")) core_dir <- "tijuanabox/core_data"
pdf_dir <- file.path(core_dir, "plan_pdfs")

# Every PDF has same-stem files in these folders (stem = PDF name without extension).
derived_folders <- data.frame(
  folder = c("plan_pdfs", "plan_txts_raw", "plan_txts_raw_pages", "plan_txts_clean", "parsed_files"),
  ext    = c("pdf", "txt", "parquet", "parquet", "parquet"),
  stringsAsFactors = FALSE)

# Paths of the existing derived files for a vector of PDF file names.
derived_paths <- function(pdf_files) {
  if (length(pdf_files) == 0) return(data.frame(pdf = character(), folder = character(), path = character()))
  stems <- tools::file_path_sans_ext(pdf_files)
  out <- do.call(rbind, lapply(seq_len(nrow(derived_folders)), function(i) {
    data.frame(pdf = pdf_files, folder = derived_folders$folder[i],
               path = file.path(core_dir, derived_folders$folder[i],
                                paste0(stems, ".", derived_folders$ext[i])),
               stringsAsFactors = FALSE)
  }))
  out[file.exists(out$path), ]
}

# Append rows to a CSV, writing the header only when the file is new.
append_csv <- function(df, path) {
  if (nrow(df) == 0) return(invisible())
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  write.table(df, path, sep = ",", row.names = FALSE, qmethod = "double",
              col.names = !file.exists(path), append = file.exists(path))
}
