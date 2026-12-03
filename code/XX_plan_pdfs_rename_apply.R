# XX_plan_pdfs_rename_apply.R — applies output/plan_pdfs_rename_plan.csv.
#
# Safe by default: does nothing but validate unless APPLY is TRUE.
#   APPLY <- TRUE; source("code/XX_plan_pdfs_rename_apply.R")
#
# Before renaming it writes a timestamped backup of the old -> new mapping
# (output/plan_pdfs_rename_backup_<timestamp>.csv); undo with the revert block at the bottom.
# Re-run XX_plan_pdfs_rename_plan.R first if files changed since the plan was made.

library(dplyr)

if (!exists("APPLY")) APPLY <- FALSE

pp_dir    <- "tijuanabox/core_data/plan_pdfs"
plan_path <- "output/plan_pdfs_rename_plan.csv"

plan <- read.csv(plan_path, stringsAsFactors = FALSE)
files_before <- list.files(pp_dir)

# --- Pre-flight checks (stop on any failure) ----------------------------------
stopifnot(
  "plan has duplicate old names"          = !anyDuplicated(plan$file),
  "plan has duplicate new names"          = !anyDuplicated(tolower(plan$new_file)),
  "plan flags collisions"                 = !any(plan$collision),
  "plan flags existing targets"           = !any(plan$exists_already),
  "some old files are missing"            = all(plan$file %in% files_before),
  "a new name already exists in folder"   = !any(plan$new_file %in% setdiff(files_before, plan$file)),
  "a new name is >= 120 characters"       = all(nchar(plan$new_file) < 120))

message("Pre-flight OK: ", nrow(plan), " renames planned, ", length(files_before), " files in folder.")

if (!APPLY) {
  message("APPLY is FALSE: nothing renamed. Set APPLY <- TRUE and re-source to apply.")
} else {
  # --- Backup mapping ---------------------------------------------------------
  backup_path <- sprintf("output/plan_pdfs_rename_backup_%s.csv", format(Sys.time(), "%Y%m%d_%H%M%S"))
  write.csv(select(plan, file, new_file), backup_path, row.names = FALSE)
  message("Backup written: ", backup_path)

  # --- Rename -----------------------------------------------------------------
  ok <- file.rename(file.path(pp_dir, plan$file), file.path(pp_dir, plan$new_file))
  message("Renamed: ", sum(ok), " of ", nrow(plan))
  if (!all(ok)) warning("Failed renames: ", paste(plan$file[!ok], collapse = ", "))

  # --- Verify -----------------------------------------------------------------
  files_after <- list.files(pp_dir)
  checks <- c(
    same_file_count     = length(files_after) == length(files_before),
    all_new_present     = all(plan$new_file[ok] %in% files_after),
    no_old_names_left   = !any(plan$file[ok] %in% files_after),
    untouched_unchanged = setequal(intersect(files_before, files_after), setdiff(files_before, plan$file[ok])))
  print(checks)
  message("Files before/after: ", length(files_before), " / ", length(files_after))
  if (!all(checks)) warning("Verification failed; use the backup mapping to revert.")
}

# --- Revert (manual): point backup_path at the backup CSV and run ---------------
# b <- read.csv(backup_path, stringsAsFactors = FALSE)
# file.rename(file.path(pp_dir, b$new_file), file.path(pp_dir, b$file))
