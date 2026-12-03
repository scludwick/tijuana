# 00c_download_chapter_pages.R — (re)download plans whose planlinks.csv row is a
# "chapters" landing page (many PDFs per Region_Year), e.g. Region_11_2018.
#
# 00_scraping.R only handles one direct file URL per row, so landing pages were
# expanded by hand into a URL list. The expansion is stored in
# url_prefix_map.json: { "<pdf url>": "<filename prefix>" }, e.g.
#   "http://.../2018/09/01-Cover_Sep-2018.pdf": "Region_11_2018_plan"
# which yields plan_pdfs/Region_11_2018_plan_01-Cover_Sep-2018.pdf (the
# slug-prefixed naming used by the earlier downloads and their text outputs).
#
# Usage (from the project root, in your own R session):
#   REGION_YEARS <- "Region_11_2018"; DRY_RUN <- TRUE;  source("code/00c_download_chapter_pages.R")
#   DRY_RUN <- FALSE;                                    source("code/00c_download_chapter_pages.R")
#
# Safe by default: DRY_RUN reports only; existing files are skipped unless CLOBBER;
# a download is kept only if it starts with the %PDF magic bytes; nothing is
# deleted except a failed (non-PDF) download of that same file.

library(jsonlite)

if (!exists("REGION_YEARS")) REGION_YEARS <- "Region_11_2018"
if (!exists("DRY_RUN"))      DRY_RUN <- FALSE
if (!exists("CLOBBER"))      CLOBBER <- FALSE

dest_dir <- "tijuanabox/core_data/plan_pdfs"
log_path <- "output/downloads/chapter_page_downloads.csv"
stopifnot(dir.exists(dest_dir), file.exists("url_prefix_map.json"))

# Same logic as sanitize_filename() in 00_scraping.R
sanitize_filename <- function(x) {
  x <- gsub("+", " ", x, fixed = TRUE)
  x <- vapply(x, function(s) tryCatch(URLdecode(s), error = function(e) s),
              character(1), USE.NAMES = FALSE)
  gsub("[[:space:]\u00a0]", "_", x, perl = TRUE)
}
is_pdf_file <- function(path) {
  file.exists(path) && file.size(path) >= 5 &&
    identical(readBin(path, "raw", 5), charToRaw("%PDF-"))
}

map <- fromJSON("url_prefix_map.json")
todo <- data.frame(url = names(map), prefix = unname(unlist(map)), stringsAsFactors = FALSE)
# Zero-pad the region number (Region_1_ -> Region_01_), as 00_scraping.R does
todo$prefix <- sub("^Region_([0-9])_", "Region_0\\1_", todo$prefix)
todo$region_year <- sub("^(Region_[0-9]+_[0-9]{4}).*$", "\\1", todo$prefix)
todo <- todo[todo$region_year %in% REGION_YEARS, ]
todo$file <- paste0(todo$prefix, "_", sanitize_filename(basename(sub("\\?.*$", "", todo$url))))
todo$path <- file.path(dest_dir, todo$file)
todo$status <- ifelse(file.exists(todo$path) & !CLOBBER, "exists", "to_download")

message(nrow(todo), " URL(s) for ", paste(REGION_YEARS, collapse = ", "), ": ",
        sum(todo$status == "exists"), " already on disk, ",
        sum(todo$status == "to_download"), " to download.")

if (DRY_RUN) {
  print(todo[, c("status", "file")], row.names = FALSE)
  message("\nDRY_RUN: nothing downloaded. Set DRY_RUN <- FALSE and re-source to apply.")
} else {
  for (i in which(todo$status == "to_download")) {
    todo$status[i] <- tryCatch({
      download.file(todo$url[i], destfile = todo$path[i], mode = "wb", quiet = TRUE)
      if (is_pdf_file(todo$path[i])) "downloaded" else {
        file.remove(todo$path[i]); "failed_not_pdf"
      }
    }, error = function(e) {
      if (file.exists(todo$path[i])) file.remove(todo$path[i])
      paste0("failed: ", conditionMessage(e))
    })
    Sys.sleep(0.5)   # be polite to the host
  }
  write.csv(todo[, c("region_year", "file", "url", "status")], log_path, row.names = FALSE)
  print(table(sub(":.*", "", todo$status)))
  message("Log written to ", log_path)
}
