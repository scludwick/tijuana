# download plans from spreadsheet
CLOBBER <- FALSE  # Set TRUE to re-download already-existing PDFs

library(dplyr)
library(stringr)
library(httr)
irwm_db <- read.csv("tijuanabox/core_data/planlinks.csv")
irwm_db <- irwm_db %>%
  mutate(region_num = str_trim(str_extract(IRWM_Region, "^([^-]+)")),
         # Zero-pad to two digits so Region_YYYY prefixes sort numerically.
         # planlinks.csv is already padded; this keeps an unpadded entry from
         # reintroducing Region_1_ alongside Region_01_.
         region_num = str_pad(region_num, width = 2, side = "left", pad = "0"),
         region_year = paste0("Region_", region_num, "_", year)) %>%
  select(-region_num)

urls   <- irwm_db$url
planloc <- "tijuanabox/core_data/plan_pdfs"

# Raw URL basename -> filename: "+" and %20 are encoded spaces, so decode once
# (turning "+" into a space first so a literal %2B survives), then replace every
# whitespace character (incl. non-breaking) with "_". Prevents %20/+ twins.
sanitize_filename <- function(x) {
  x <- gsub("+", " ", x, fixed = TRUE)
  x <- vapply(x, function(s) tryCatch(URLdecode(s), error = function(e) s),
              character(1), USE.NAMES = FALSE)
  gsub("[[:space:]\u00a0]", "_", x, perl = TRUE)
}

gdrive_to_direct <- function(url) {
  # Convert Google Drive view URL to a direct download URL.
  # e.g. https://drive.google.com/file/d/{ID}/view?resourcekey={RK}
  #   -> https://drive.usercontent.google.com/download?id={ID}&export=download&confirm=t&resourcekey={RK}
  # The older drive.google.com/uc?export=download endpoint now returns a
  # sign-in HTML page; confirm=t skips the virus-scan interstitial, and the
  # resourcekey is required for older shared links.
  m <- regmatches(url, regexpr("(?<=/d/)[^/?]+", url, perl = TRUE))
  if (length(m) != 1) return(url)  # return unchanged if pattern not found
  rk <- regmatches(url, regexpr("(?<=resourcekey=)[^&#]+", url, perl = TRUE))
  paste0("https://drive.usercontent.google.com/download?id=", m,
         "&export=download&confirm=t",
         if (length(rk) == 1) paste0("&resourcekey=", rk))
}

is_gdrive_view <- function(url) {
  grepl("drive\\.google\\.com/.*/view", url)
}

gdrive_original_filename <- function(url) {
  # HEAD the direct download URL and read Content-Disposition for the original name.
  # Falls back to file ID if the header is absent or the request fails.
  file_id    <- regmatches(url, regexpr("(?<=/d/)[^/?]+", url, perl = TRUE))
  direct_url <- gdrive_to_direct(url)
  tryCatch({
    resp <- httr::HEAD(direct_url, httr::config(followlocation = TRUE))
    cd   <- httr::headers(resp)[["content-disposition"]]
    if (!is.null(cd)) {
      fname <- regmatches(cd, regexpr('(?<=filename=")[^"]+', cd, perl = TRUE))
      if (length(fname) == 1 && nchar(fname) > 0)
        return(sanitize_filename(fname))
    }
  }, error = function(e) NULL)
  paste0("gdrive_", file_id, ".pdf")   # fallback
}

clean_basename <- function(url) {
  if (is_gdrive_view(url)) return(gdrive_original_filename(url))
  # Box shared links end in a bare hash; name after the direct .pdf URL
  if (is_box_shared(url)) return(basename(box_to_direct(url)))
  # CMS file-ID links (e.g. https://cabyregion.org/?mdocs-file=697) have no
  # filename in the path, so stripping the query string would name every file
  # "cabyregion.org" and they would overwrite/skip each other. Name by the ID
  # instead; deterministic (no network), and "?" / "=" stay out of filenames.
  mdocs_id <- str_match(url, "[?&]mdocs-file=([0-9]+)")[, 2]
  if (!is.na(mdocs_id)) return(paste0("mdocs-file-", mdocs_id, ".pdf"))
  # Strip query string, get basename, sanitize (decodes URL encoding)
  bname <- basename(sub("\\?.*$", "", url))
  sanitize_filename(bname)
}

# Box folder links (".../s/{HASH}/folder/{ID}") hold multiple files and have no
# direct-download URL without the Box API or a browser; download these by hand.
is_box_folder <- function(url) {
  grepl("box\\.com/.*/folder/", url)
}

is_box_shared <- function(url) {
  grepl("^https?://([^/]+\\.)?box\\.com/s/[A-Za-z0-9]+", url) && !is_box_folder(url)
}

box_to_direct <- function(url) {
  # Box shared link (https://[sub.]app.box.com/s/{HASH}) serves an HTML preview
  # page; /shared/static/{HASH}.pdf returns the file itself. Requires the link
  # to allow direct links (open/company-wide access); otherwise Box still
  # returns HTML and the %PDF check marks it "failed".
  host <- sub("^(https?://[^/]+)/.*$", "\\1", url)
  id   <- regmatches(url, regexpr("(?<=/s/)[A-Za-z0-9]+", url, perl = TRUE))
  if (length(id) != 1) return(url)
  paste0(host, "/shared/static/", id, ".pdf")
}

resolve_url <- function(url) {
  if (is_gdrive_view(url)) gdrive_to_direct(url)
  else if (is_box_shared(url)) box_to_direct(url)
  else url
}

# Build manifest: URL -> region_year -> filename on disk
manifest <- data.frame(
  url         = urls,
  region_year = irwm_db$region_year,
  filename    = mapply(function(ry, url)
                         if (nzchar(trimws(url))) paste0(ry, "_", clean_basename(url)) else NA_character_,
                       irwm_db$region_year, urls),
  status      = NA_character_,
  stringsAsFactors = FALSE
)

# TRUE if the file begins with the %PDF magic bytes. Catches HTML sign-in /
# error pages that servers return with status 200.
is_pdf_file <- function(path) {
  if (!file.exists(path) || file.size(path) < 5) return(FALSE)
  identical(readBin(path, "raw", 5), charToRaw("%PDF-"))
}

has_url <- function(url) !is.na(url) & nzchar(trimws(url))

# Returns status: "downloaded", "skipped" (already on disk / no URL), or "failed"
download_plans <- function(url, region_year) {
  if (!has_url(url)) return("skipped")
  if (is_box_folder(url)) {
    message("Manual download needed (Box folder): ", url)
    return("manual")
  }
  download_url <- resolve_url(url)
  pdf_file     <- file.path(planloc, paste0(region_year, "_", clean_basename(url)))
  tryCatch({
    if (CLOBBER || !file.exists(pdf_file)) {
      download.file(download_url, destfile = pdf_file, mode = "wb")
      # Only enforce on .pdf names; some plans are saved as html/doc/folders.
      if (grepl("\\.pdf$", pdf_file, ignore.case = TRUE) && !is_pdf_file(pdf_file)) {
        file.remove(pdf_file)
        message("Not a PDF (removed): ", pdf_file)
        "failed"
      } else {
        "downloaded"
      }
    } else {
      message("Already downloaded: ", pdf_file)
      "skipped"
    }
  }, error = function(e) {
    message("Failed: ", pdf_file, " — ", conditionMessage(e))
    "failed"
  })
}

statuses <- mapply(download_plans, url = urls, region_year = irwm_db$region_year)
manifest$status <- statuses

write.csv(manifest, "tijuanabox/core_data/download_manifest.csv", row.names = FALSE)
message("Manifest written to tijuanabox/core_data/download_manifest.csv")


