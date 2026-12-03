# XX_audit_plan_pdfs.R — report-only audit of plan_pdfs/ redundancy.
#
# Uses file names and byte sizes only (no PDF reading, no hashing). Nothing is
# moved, renamed or deleted.
#
# Outputs (output/):
#   plan_pdfs_audit_files.csv         one row per file: flags, role, duplicate group
#   plan_pdfs_audit_pairs.csv         within-Region_Year pairs that look redundant
#   plan_pdfs_audit_region_years.csv  one row per Region_Year: structural flags
#
# Run from the project root:  source("code/XX_audit_plan_pdfs.R")

library(dplyr)
library(stringr)
library(tidyr)

pp_dir  <- "tijuanabox/core_data/plan_pdfs"
out_dir <- "output"
MIN_SECTIONS_FOR_FLAG <- 3   # "several" non-appendix section files next to a complete plan

# --- 1. Inventory -------------------------------------------------------------
ry_re <- "^Region_[0-9A-Za-z]+_+[0-9]{4}"
inv <- tibble(file = list.files(pp_dir)) |>
  mutate(size = file.size(file.path(pp_dir, file)),
         region_year = str_extract(file, ry_re) |> str_replace("^(Region_[0-9A-Za-z]+)_+", "\\1_"),
         rest = tools::file_path_sans_ext(file) |> str_remove(paste0(ry_re, "_*")),
         # lower-case alphanumerics only: makes "-", "_", "%20", "+" differences vanish
         key = rest |> URLdecode() |> str_to_lower() |> str_remove_all("[^a-z0-9]"))

# --- 2. Role of each file, from its name -------------------------------------
# complete_body : whole plan body, appendices NOT included
# complete_all  : whole plan incl. appendices (or "complete/combined/full")
# appendix      : appendix / appendices
# section       : chapter / section / volume / numbered part / cover / TOC / exec summary
inv <- inv |>
  mutate(
    r = str_to_lower(rest),
    no_app   = str_detect(r, "without[-_ ]?app|no[-_ ]?app|w/?o[-_ ]?app|excl\\w*[-_ ]?app|plan[-_ ]?only|body[-_ ]?only"),
    is_app   = str_detect(r, "(^|[-_ ])app(endix|endices|s)?([-_ ]?[a-z0-9]|$)|appendices|attachment|^[0-9]{1,2}-[a-z]([-_ .]|$)"),
    is_all   = str_detect(r, "complete(?!d)|entire|whole|full[-_ ]?(plan|document|irwm)|combined|with[-_ ]?app|w[-_ ]?app|incl\\w*[-_ ]?app|plan[-_ ]?and[-_ ]?app"),
    is_sect  = str_detect(r, paste0("(chapter|chap|ch|section|sec|part|volume|vol)[-_ ]?[0-9ivx]+|",
                                    "section[-_ ]?[a-z]([-_ .]|$)|(^|_)[0-9]{1,2}[a-z]?([-_ .]|$)|",
                                    "exec\\w*[-_ ]?summ|cover|table[-_ ]?of[-_ ]?contents|(^|[-_ ])toc([-_ ]|$)|",
                                    "acknowledg|acronym|glossary|introduction")),
    # The name carries no information about content (e.g. "?mdocs-file=695", "gdrive_<id>")
    no_info  = str_detect(r, "^\\??mdocs-file=[0-9]+$|^gdrive_[a-z0-9_-]+$"),
    role = case_when(
      no_info          ~ "unnamed",
      no_app & is_all  ~ "complete_body",
      no_app           ~ "complete_body",
      is_all & !is_app ~ "complete_all",
      is_all & is_app  ~ "complete_all",      # e.g. "Complete_Plan_with_Appendices"
      is_app           ~ "appendix",
      is_sect          ~ "section",
      TRUE             ~ "other"),
    # "Appendices" in the name alone usually means a combined appendix volume
    role = if_else(role == "complete_body" & is_app & !str_detect(r, "without|no[-_ ]?app|w/?o"), "appendix", role)
  ) |>
  select(-r, -no_app, -is_app, -is_all, -is_sect, -no_info)

# --- 3. Exact-size groups (byte-identical candidates) -------------------------
inv <- inv |>
  group_by(size) |>
  mutate(size_group_n = n(), size_group_ry = n_distinct(region_year)) |>
  ungroup() |>
  mutate(same_size_other_ry = size_group_ry > 1,
         same_size_same_ry  = size_group_n > size_group_ry | (size_group_n > 1 & size_group_ry == 1))

# --- 4. Within-Region_Year pairs ---------------------------------------------
related <- function(a, b) {
  s <- if (nchar(a) <= nchar(b)) a else b
  l <- if (nchar(a) <= nchar(b)) b else a
  if (nchar(s) < 10) return(NA_character_)
  if (s == l) return("same_name")
  # "appendix1" vs "appendix10", "sec1" vs "sec10": a numbered sibling, not a variant
  numbered_sibling <- str_detect(s, "[0-9]$") && str_detect(str_sub(l, nchar(s) + 1, nchar(s) + 1), "[0-9]")
  if (str_starts(l, fixed(s)) && !numbered_sibling) return("prefix")  # ...LandUse vs ...LandUse-td3s
  if (str_ends(l, fixed(s)))   return("suffix")        # e.g. slug_ + original name
  NA_character_
}

pairs <- inv |>
  select(region_year, file, size, key) |>
  inner_join(select(inv, region_year, file2 = file, size2 = size, key2 = key),
             by = "region_year", relationship = "many-to-many") |>
  filter(file < file2) |>
  mutate(name_rel  = mapply(related, key, key2),
         same_size = size == size2) |>
  filter(!is.na(name_rel) | same_size) |>
  mutate(
    pair_type = case_when(
      same_size & !is.na(name_rel) ~ "A_same_size_and_name",
      same_size                    ~ "B_same_size_different_name",
      TRUE                         ~ "C_name_related_different_size"),
    size_ratio = round(pmax(size, size2) / pmin(size, size2), 2)) |>
  arrange(pair_type, region_year, file) |>
  select(pair_type, region_year, file, size, file2, size2, name_rel, size_ratio)

# --- 5. File-level flags ------------------------------------------------------
in_pair <- unique(c(pairs$file[pairs$pair_type != "C_name_related_different_size"],
                    pairs$file2[pairs$pair_type != "C_name_related_different_size"]))
in_pairC <- unique(c(pairs$file[pairs$pair_type == "C_name_related_different_size"],
                     pairs$file2[pairs$pair_type == "C_name_related_different_size"]))

# Within an exact-duplicate group, suggest keeping the shortest name (the
# un-slugged one); ties broken alphabetically. Suggestion only.
inv <- inv |>
  group_by(region_year, size) |>
  mutate(dup_rank = if_else(n() > 1 & file %in% in_pair, rank(nchar(file) + 1e-6 * rank(file), ties.method = "first"), NA_integer_)) |>
  ungroup() |>
  mutate(
    suggest = case_when(
      !is.na(dup_rank) & dup_rank == 1 ~ "keep",
      !is.na(dup_rank)                 ~ "redundant_candidate",
      file %in% in_pairC               ~ "review_name_related",
      TRUE                             ~ NA_character_),
    odd_chars = str_detect(file, "[?=%+,&'#]|__|[()]|\\s"))

# --- 6. Region_Year structure flags ------------------------------------------
# Count roles after dropping the redundant candidates.
eff <- inv |> filter(is.na(suggest) | suggest != "redundant_candidate")

ry <- eff |>
  group_by(region_year) |>
  summarise(
    n_files        = n(),
    n_complete_all = sum(role == "complete_all"),
    n_complete_body= sum(role == "complete_body"),
    n_appendix     = sum(role == "appendix"),
    n_section      = sum(role == "section"),
    n_other        = sum(role == "other"),
    n_unnamed      = sum(role == "unnamed"),
    largest_mb     = round(max(size) / 1e6, 1),
    largest_file   = file[which.max(size)],
    rest_mb        = round((sum(size) - max(size)) / 1e6, 1),
    .groups = "drop") |>
  mutate(
    size_ratio_rest_to_largest = round(rest_mb / largest_mb, 2),
    flag_complete_plus_sections =
      (n_complete_all + n_complete_body) >= 1 & n_section >= MIN_SECTIONS_FOR_FLAG,
    flag_complete_all_plus_appendices = n_complete_all >= 1 & n_appendix >= 2,
    flag_multiple_complete = (n_complete_all + n_complete_body) >= 2,
    # Weak signal: the largest file is about as big as everything else together,
    # which is what a combined PDF plus its own split parts looks like.
    flag_largest_approx_rest = n_files >= 3 & size_ratio_rest_to_largest >= 0.8 &
      size_ratio_rest_to_largest <= 1.2) |>
  left_join(inv |> group_by(region_year) |>
              summarise(n_redundant_candidates = sum(suggest == "redundant_candidate", na.rm = TRUE),
                        n_review_name_related  = sum(suggest == "review_name_related", na.rm = TRUE),
                        .groups = "drop"),
            by = "region_year") |>
  mutate(n_flags = flag_complete_plus_sections + flag_complete_all_plus_appendices +
           flag_multiple_complete + flag_largest_approx_rest)

# Manual review notes: code/XX_audit_plan_pdfs_reviewed.csv (region_year, flag,
# n_files_reviewed, note, date). A flag counts as reviewed_ok only while the
# Region_Year still has the same number of files as when it was reviewed;
# if files are added or removed it reopens as review_stale.
reviewed_path <- "code/XX_audit_plan_pdfs_reviewed.csv"
reviewed <- if (file.exists(reviewed_path)) {
  read.csv(reviewed_path, stringsAsFactors = FALSE)
} else {
  data.frame(region_year = character(), flag = character(),
             n_files_reviewed = integer(), note = character(), date = character())
}

flag_status <- ry |>
  select(region_year, n_files, starts_with("flag_")) |>
  tidyr::pivot_longer(starts_with("flag_"), names_to = "flag", values_to = "raised") |>
  filter(raised) |>
  mutate(flag = str_remove(flag, "^flag_")) |>
  left_join(select(reviewed, region_year, flag, n_files_reviewed, note), by = c("region_year", "flag")) |>
  mutate(status = case_when(is.na(n_files_reviewed)    ~ "open",
                            n_files_reviewed == n_files ~ "reviewed_ok",
                            TRUE                        ~ "review_stale"))

ry <- ry |>
  left_join(flag_status |> group_by(region_year) |>
              summarise(flags_open        = paste(flag[status != "reviewed_ok"], collapse = "; "),
                        flags_reviewed_ok = paste(flag[status == "reviewed_ok"], collapse = "; "),
                        .groups = "drop"),
            by = "region_year") |>
  mutate(across(c(flags_open, flags_reviewed_ok), ~ coalesce(.x, "")),
         n_flags_open = lengths(str_split(flags_open, "; ")) * (flags_open != "")) |>
  arrange(desc(n_flags_open), desc(n_flags), region_year)

# --- 7. Write and summarise ---------------------------------------------------
write.csv(select(inv, region_year, file, size, role, suggest, same_size_other_ry, odd_chars),
          file.path(out_dir, "plan_pdfs_audit_files.csv"), row.names = FALSE)
write.csv(pairs, file.path(out_dir, "plan_pdfs_audit_pairs.csv"), row.names = FALSE)
write.csv(ry, file.path(out_dir, "plan_pdfs_audit_region_years.csv"), row.names = FALSE)

message("Files: ", nrow(inv), " in ", n_distinct(inv$region_year), " Region_Years")
print(count(pairs, pair_type))
message("Cross-Region_Year same-size files: ", sum(inv$same_size_other_ry))
message("Names with odd characters: ", sum(inv$odd_chars))
print(inv |> count(role))
print(ry |> summarise(across(starts_with("flag_"), sum)))
message("Structure flags: ", sum(flag_status$status == "reviewed_ok"), " reviewed_ok, ",
        sum(flag_status$status == "review_stale"), " stale, ",
        sum(flag_status$status == "open"), " open")
print(filter(flag_status, status != "reviewed_ok") |> select(region_year, flag, status))
