# Remove "twin" PDFs in plan_pdfs/ whose names differ only by URL-encoding or
# punctuation (%20, +, -, _) and whose contents are byte-identical (MD5).
# See DUPLICATES.md.
#
# Safe by default:
#   - DRY_RUN = TRUE only reports what would happen.
#   - Twins are MOVED to a quarantine folder, not deleted, unless DELETE = TRUE.
#   - Only groups with identical MD5 are touched; non-identical groups
#     (e.g. Region_08_2007 GBA-IRWMP vs GBA_IRWMP) are reported and skipped.
#   - Keeper: the name with no '%' or '+', then the plain-underscore name,
#     then alphabetical.
# The same-stem files in plan_txts_raw, plan_txts_raw_pages, plan_txts_clean and
# parsed_files are quarantined too (mirrored subfolders + quarantine_manifest.csv).
# Extracts in raw_extracted_networks/ etc. are NOT touched; rerun stage 03+.

library(stringr)
library(dplyr)

DRY_RUN <- FALSE
DELETE  <- FALSE

pdf_dir <- "tijuanabox/core_data/plan_pdfs"
q_dir   <- "tijuanabox/core_data/_quarantine_twins"

norm_stem <- function(x) {
  x |>
    basename() |>
    URLdecode() |>
    str_remove("\\.pdf$") |>
    str_to_lower() |>
    str_replace_all("[^a-z0-9]+", "_") |>
    str_remove_all("^_|_$")
}

files <- list.files(pdf_dir, pattern = "\\.pdf$", full.names = TRUE)

twins <- tibble(path = files, stem = norm_stem(files)) |>
  group_by(stem) |>
  filter(n() > 1) |>
  ungroup() |>
  mutate(md5 = unname(tools::md5sum(path)))

groups <- twins |>
  group_by(stem) |>
  mutate(identical = n_distinct(md5) == 1) |>
  ungroup()

skipped <- groups |> filter(!identical)
if (nrow(skipped) > 0) {
  message("Skipping ", n_distinct(skipped$stem), " non-identical group(s) (review manually):")
  message(paste0("  ", basename(skipped$path), collapse = "\n"))
}

to_remove <- groups |>
  filter(identical) |>
  group_by(stem) |>
  arrange(str_detect(basename(path), "[%+]"),
          str_detect(basename(path), "-"),
          basename(path), .by_group = TRUE) |>
  slice(-1) |>
  ungroup()

# Derived files share the PDF's exact stem; one entry per (folder, extension).
core_dir <- dirname(pdf_dir)
derived  <- tibble(folder = c("plan_pdfs", "plan_txts_raw", "plan_txts_raw_pages",
                              "plan_txts_clean", "parsed_files"),
                   ext    = c("pdf", "txt", "parquet", "parquet", "parquet"))

to_move <- derived |>
  rowwise() |>
  reframe(folder, path = file.path(core_dir, folder,
                                   paste0(tools::file_path_sans_ext(basename(to_remove$path)),
                                          ".", ext))) |>
  filter(file.exists(path))

message(nrow(to_remove), " twin PDF(s); ", nrow(to_move), " file(s) total to ",
        if (DELETE) "delete" else "move to quarantine", ":")
print(count(to_move, folder))

if (DRY_RUN) {
  message("\nDRY_RUN = TRUE: nothing changed. Set DRY_RUN <- FALSE to apply.")
} else if (DELETE) {
  ok <- file.remove(to_move$path)
  message(sum(ok), " file(s) deleted.")
} else {
  # Mirror the stage folders inside the quarantine so files can be restored.
  dest <- file.path(q_dir, to_move$folder, basename(to_move$path))
  for (dd in unique(dirname(dest))) dir.create(dd, recursive = TRUE, showWarnings = FALSE)
  ok <- file.rename(to_move$path, dest)
  message(sum(ok), " of ", nrow(to_move), " file(s) moved to ", q_dir)
  # Append (never overwrite) so earlier runs stay in the manifest; skip if empty.
  if (nrow(to_move) > 0) {
    manifest <- file.path(q_dir, "quarantine_manifest.csv")
    write.table(mutate(to_move, quarantined_to = dest, moved = ok),
                manifest, sep = ",", row.names = FALSE, qmethod = "double",
                col.names = !file.exists(manifest), append = file.exists(manifest))
  }
}

