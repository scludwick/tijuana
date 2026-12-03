# 03_sanitize_names.R — plan and apply ASCII-safe file names for plan_pdfs/.
# Replaces 03c_rename_plan.R and 03d_rename_apply.R. See docs/plan_pdf_audit.md.
#
# Sanitized names: ASCII only, characters [A-Za-z0-9_.-], single underscores, no
# trailing underscore before the extension, total length < MAX_LEN. The Region_Year
# prefix is never altered beyond collapsing the underscores.
#
# Always writes the plan (only files whose name changes) to
#   output/audit/plan_pdfs/rename_plan.csv
#   file, new_file, reasons, collision (should be all FALSE), exists_already
# and runs pre-flight checks. Renames nothing unless APPLY is TRUE:
#   APPLY <- TRUE; source("code/audit_plan_pdfs/03_sanitize_names.R")
#
# When applied it
#   1. writes output/audit/plan_pdfs/rename_backup_<timestamp>.csv (old -> new),
#   2. renames the PDFs and their same-stem files in plan_txts_raw, plan_txts_raw_pages,
#      plan_txts_clean and parsed_files,
#   3. appends every rename to core_data/filename_renames.csv (folder, old_name, new_name, date),
#   4. verifies the result. To revert, swap old_name/new_name from the backup or the log.
# Extracts are NOT touched; rerun stage 03+ for affected Region_Years.

library(dplyr)
library(stringr)

source("code/audit_plan_pdfs/_helpers.R")

if (!exists("APPLY")) APPLY <- FALSE
if (!exists("out_dir")) out_dir <- "output/audit/plan_pdfs"
MAX_LEN <- 120   # total file name length must be strictly below this

sanitize <- function(file) {
  ext  <- tools::file_ext(file)
  stem <- tools::file_path_sans_ext(file)
  stem <- stringi::stri_trans_nfc(stem)
  stem <- stem |>
    str_replace_all("\\?mdocs-file=", "mdocs-file-") |>
    str_replace_all("&", "_and_") |>
    # browser duplicate suffix "(1)" -> "_1"
    str_replace_all("\\s*\\(([0-9]+)\\)", "_\\1") |>
    stringi::stri_trans_general("Latin-ASCII") |>
    str_replace_all("[^A-Za-z0-9_.-]", "_") |>
    str_replace_all("_{2,}", "_") |>
    str_remove("^_+|_+$")
  paste0(stem, ".", str_to_lower(ext))
}

# --- Plan -------------------------------------------------------------------------
inv <- tibble(file = list.files(pdf_dir, pattern = "\\.[Pp][Dd][Ff]$")) |>
  mutate(new_file = sanitize(file))

# Truncate over-long names; the original-name hash keeps truncated names distinct
too_long <- nchar(inv$new_file) >= MAX_LEN
if (any(too_long)) {
  h <- vapply(inv$file[too_long], \(x) substr(digest::digest(x, algo = "md5", serialize = FALSE), 1, 6), "")
  stem <- tools::file_path_sans_ext(inv$new_file[too_long])
  keep <- MAX_LEN - 1 - 4 - 7   # ".pdf" + "_" + 6-char hash
  inv$new_file[too_long] <- paste0(str_remove(str_sub(stem, 1, keep), "[_.-]+$"), "_", h, ".pdf")
}

plan <- inv |>
  mutate(
    reasons = purrr::pmap_chr(list(file, new_file), \(f, n) {
      r <- c(if (str_detect(f, "[?=]"))    "query_chars",
             if (str_detect(f, "[^ -~]"))  "non_ascii",
             if (str_detect(f, "&"))       "ampersand",
             if (str_detect(f, ","))       "comma",
             if (str_detect(f, "[()]"))    "parens",
             if (str_detect(f, "\\s"))     "space",
             if (str_detect(f, "__"))      "double_underscore",
             if (nchar(f) >= MAX_LEN)      "too_long",
             if (str_detect(f, "\\.PDF$")) "upper_ext")
      paste(r, collapse = "; ")
    }),
    collision_key = str_to_lower(new_file)) |>
  group_by(collision_key) |>
  mutate(collision = n() > 1) |>
  ungroup() |>
  mutate(exists_already = new_file != file & new_file %in% file) |>
  filter(new_file != file) |>
  select(file, new_file, reasons, collision, exists_already)

dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
write.csv(plan, file.path(out_dir, "rename_plan.csv"), row.names = FALSE)

message("Files to rename: ", nrow(plan), " of ", nrow(inv))
message("Collisions among new names: ", sum(plan$collision))
message("New name already exists as another file: ", sum(plan$exists_already))
message("Max new name length: ", max(nchar(inv$new_file)))
message("Non-ASCII or disallowed chars remaining: ",
        sum(str_detect(inv$new_file, "[^A-Za-z0-9_.-]") | str_detect(inv$new_file, "__")))

# --- Derived files and pre-flight checks -------------------------------------------
files_before <- list.files(pdf_dir)
moves <- derived_paths(plan$file) |>
  inner_join(select(plan, pdf = file, new_pdf = new_file), by = "pdf") |>
  mutate(new_path = file.path(dirname(path),
                              paste0(tools::file_path_sans_ext(new_pdf), ".", tools::file_ext(path))))

stopifnot(
  "plan has duplicate old names"        = !anyDuplicated(plan$file),
  "plan has duplicate new names"        = !anyDuplicated(tolower(plan$new_file)),
  "plan flags collisions"               = !any(plan$collision),
  "plan flags existing targets"         = !any(plan$exists_already),
  "a new name already exists in folder" = !any(plan$new_file %in% setdiff(files_before, plan$file)),
  "a new name is >= 120 characters"     = all(nchar(plan$new_file) < MAX_LEN),
  "a derived-file target already exists" = !any(file.exists(moves$new_path)))

message("Pre-flight OK: ", nrow(plan), " PDF renames, ", nrow(moves), " files in total (with derived).")

# --- Apply ------------------------------------------------------------------------
if (nrow(plan) == 0) {
  message("Nothing to rename.")
} else if (!APPLY) {
  message("APPLY is FALSE: nothing renamed. Set APPLY <- TRUE and re-source to apply.")
} else {
  backup_path <- file.path(out_dir, sprintf("rename_backup_%s.csv", format(Sys.time(), "%Y%m%d_%H%M%S")))
  write.csv(select(plan, file, new_file), backup_path, row.names = FALSE)
  message("Backup written: ", backup_path)

  ok <- file.rename(moves$path, moves$new_path)
  message("Renamed: ", sum(ok), " of ", nrow(moves), " files")
  if (!all(ok)) warning("Failed renames: ", paste(moves$path[!ok], collapse = ", "))

  append_csv(transmute(moves[ok, ], folder, old_name = basename(path), new_name = basename(new_path),
                       date = as.character(Sys.Date())),
             file.path(core_dir, "filename_renames.csv"))

  files_after <- list.files(pdf_dir)
  pdf_ok <- ok[moves$folder == "plan_pdfs"]
  pdf_moves <- moves[moves$folder == "plan_pdfs", ]
  checks <- c(
    same_file_count     = length(files_after) == length(files_before),
    all_new_present     = all(pdf_moves$new_pdf[pdf_ok] %in% files_after),
    no_old_names_left   = !any(pdf_moves$pdf[pdf_ok] %in% files_after),
    untouched_unchanged = setequal(intersect(files_before, files_after),
                                   setdiff(files_before, pdf_moves$pdf[pdf_ok])))
  print(checks)
  if (!all(checks)) warning("Verification failed; use the backup mapping to revert.")
}
