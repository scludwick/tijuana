# build_gov_entities_dict.R
# Builds gov_entities_dict.csv — a canonical Agency <-> Abbreviation map for
# federal, California state, and local government entities relevant to California
# Groundwater Sustainability Plans. Consumed by step4's disambiguation pass.
#
# Each output row has three columns:
#   - State   : "federal", "California", "local", or empty (cross-cutting concept
#               acronyms like DAC, PRISM, NCCAG, GWMP). Kept so the downstream
#               code can recognize which agencies get a "California " prefix.
#   - Agency  : canonical agency name, in natural form ("Army Corps of
#               Engineers"). Step 3 feeds names to the entity ruler as-is;
#               step 4 underscore-joins them via to_concat() when it loads them.
#   - Abbr    : an alias for Agency (acronym, alternative name, etc.). One
#               agency can appear in multiple rows with different Abbr values;
#               the disambiguator treats each as an alias of the canonical Agency.
#
# Inputs (both expected in this folder, core_code/dicts/):
#   - govscienceuseR_agencies.RDS        — base agency table from the
#                                          govscienceuseR package output.
#                                          Copy in from data/Multipurpose_Files/
#                                          if not already present.
#   - govsci_custom_abbreviations.csv    — hand-curated (State, Agency, Abbr)
#                                          tuples, formerly the inline customabbr
#                                          rbind(...) table in
#                                          Text_Gov_Network_Methods_Paper/Code/utils/govscicleaning.R
#
# Output (this folder):
#   - gov_entities_dict.csv              — read by step4 via the
#                                          gov_entities_dict_core filekey row.
#
# What this replaces: the cleaning that used to run inside step4's Section 1
# (source(govscicleaning_script) -> clean_entities(...) -> saveRDS(govsci_tbl_clean))
# is now a build artifact. Step4 just reads the CSV. The legacy govscicleaning.R
# script stays in the paper directory untouched for paper-specific code that
# still depends on it.
#
# CA-only scope: we analyze only California GSPs, so non-CA, non-federal,
# non-local base rows are filtered out. State column is preserved on output
# because the California-prefix step (a CA-row canonical "California <Agency>")
# depends on it.
#
# Run from core_code/dicts/ (the sibling build_water_*_dictionary notebooks use
# the same "DICTS_DIR <- '.'" convention).

suppressPackageStartupMessages({
  library(stringr)
  library(dplyr)
  library(data.table)
})

# === Paths ===
DICTS_DIR  <- "."
BASE_RDS   <- file.path(DICTS_DIR, "govscienceuseR_agencies.RDS")
CUSTOM_CSV <- file.path(DICTS_DIR, "govsci_custom_abbreviations.csv")
OUT_CSV    <- file.path(DICTS_DIR, "gov_entities_dict.csv")

STATES_KEEP <- c("California", "federal", "local")  # base-table filter

# === 1. Load base table ===
if (!file.exists(BASE_RDS)) {
  stop("Missing base RDS: ", BASE_RDS,
       "\nCopy it in: cp data/Multipurpose_Files/govscienceuseR_agencies.RDS ",
       DICTS_DIR, "/")
}
govtbl <- readRDS(BASE_RDS)
cat(sprintf("loaded base: %d rows, cols = %s\n",
            nrow(govtbl), paste(names(govtbl), collapse = ", ")))

# === 2. Strip leading geographic prefixes and reorder multi-clause agency names ===
# Removes "The", "California", "United States", "US"/"U.S." prefixes from Agency.
# Then for names with org-words (Department/Bureau/Agency/etc.) appearing after a
# comma, reorder so the org-word phrase moves to the front.
govtbl$Agency <- str_remove(govtbl$Agency, "^The\\s")
govtbl$Agency <- str_remove(govtbl$Agency, "^California\\s")
govtbl$Agency <- str_remove(govtbl$Agency, "^United\\sStates\\s")
govtbl$Agency <- str_remove(govtbl$Agency, "^(US\\s|U\\.S\\.\\s){1,}")

# CA-only project: drop base-table rows from other states
govtbl <- govtbl[govtbl$State %in% STATES_KEEP, ]
cat(sprintf("after state filter: %d rows\n", nrow(govtbl)))

# Reorder agency name so an org-word phrase (Department/Bureau/...) sits at front
org_words <- c("Administration", "Agency", "Association", "Associates", "Authority",
               "Board", "Bureau", "Center", "^Consult[a-z]+$",
               "Commission", "Council", "County", "Department", "Datacenter", "District",
               "Foundation", "Government[s]*", "Group",
               "Institute", "LLC", "Laboratory", "Office", "Service", "Society", "Survey",
               "Univeristy")
org_phrases <- as.vector(outer(org_words, c("of", "on", "for"), paste, sep = " "))
org_phrases <- paste(org_phrases, collapse = "|")

spl <- strsplit(govtbl$Agency, ",\\s*")
orgs_reordered <- sapply(seq_along(spl), function(i) {
  if (sum(grepl(org_phrases, spl[[i]])) > 0) {
    first_hit <- grep(org_phrases, spl[[i]])[1]
    sorted <- c(spl[[i]][first_hit:length(spl[[i]])], spl[[i]][-(first_hit:length(spl[[i]]))])
    if (length(sorted) > 1) {
      sorted <- c(paste(sorted[1], sorted[2]), sorted[-(1:2)])
    }
    sorted
  } else {
    spl[[i]]
  }
})
orgs_with_commas <- sapply(orgs_reordered, function(x) paste(x, collapse = ", "))
govtbl$Agency <- sapply(strsplit(orgs_with_commas, ",*\\s+"),
                        function(x) paste(x, collapse = " "))

# Drop rows whose Agency is just an acronym (no lowercase letters; some carry
# stray control characters, e.g. "\bUSGS\b"). The customabbr table provides
# proper canonical expansions for the ones we care about.
govtbl <- govtbl[!grepl("^[^a-z]+$", govtbl$Agency, perl = TRUE), ]
govtbl <- govtbl[order(govtbl$Agency), ]
cat(sprintf("after prefix strip + reorder + acronym drop: %d rows\n", nrow(govtbl)))

# === 3. Drop hand-curated bad rows from the base table ===
# These are names that survived the base import but either are wrong (acronyms
# misplaced as full names), duplicate other rows, or are unofficial spellings.
# The customabbr table covers the right canonical for each in the next step.
drop_agencies <- c(
  "Agriculture Department",
  "Archives National Archives and Records Administration",
  "Bureau of Alcohol and Tobacco Tax and Trade",
  "Alcohol Tobacco Firearms and Explosives Bureau",
  "Bureau of Consumer Financial Protection",
  "Bureau of the Census",
  "Energy Commission",
  "Governor’s Office of Business and Economic Development",
  "Office of Statewide Health Planning and Development",
  "CDC",
  "Commerce Department",
  "Consumer Services, and Housing Agency California Business",
  "Department of Transportation",
  "Defense Department",
  "Energy Department",
  "Education Department",
  "Environmental Protection Agency",
  "Department of Veterans Affairs",
  "Fair Housing and Equal Opportunity",
  "Fannie Mae", "Freddie Mac", "Ginnie Mae",
  "Health and Human Services Department",
  "Homeland Security Department",
  "Indian Affairs",
  "Interior Department",
  "Interpol",
  "Justice Department",
  "Kennedy Center",
  "Labor Department",
  "NASA",
  "Archives National Archives and Records Administration",
  "National Library of Agriculture",
  "NationalMarineFisheriesService",
  "NOAA Fisheries",
  "Northwest Power Planning Council",
  "NRC",
  "Office for Civil Rights Department of Health and Human Services",
  "Office of Health Information Integrity",
  "Open World Leadership Center",
  "Presidential Scholars Commission",
  "Prisoner of War and Missing in Action Accounting Agency",
  "Science Office",
  "Treasury Department",
  "Veterans Affairs Department",
  "and Geologists Board of Professional Engineers Land Surveyors",
  "and Suisun Board of Pilot Commissioners for the Bays of San Francisco San Pablo",
  "House of Representatives",
  "Indoor Air Quality",
  "Senate"
)
govtbl <- govtbl[!(govtbl$Agency %in% drop_agencies), ]
cat(sprintf("after drop list: %d rows\n", nrow(govtbl)))

# === 4. Append custom abbreviations ===
# Loaded from govsci_custom_abbreviations.csv (previously the inline customabbr
# rbind(...) in govscicleaning.R). 461 hand-curated (State, Agency, Abbr) tuples.
# Some rows have empty State — those are cross-cutting concept acronyms (DAC,
# NCCAG, PRISM, GWMP, MCL, InSAR, IAQ, GDE, DACs). They bypass the base-table
# state filter and ride through to the output unchanged.
customabbr <- read.csv(CUSTOM_CSV, stringsAsFactors = FALSE,
                       na.strings = "", colClasses = "character")
stopifnot(identical(names(customabbr), c("State", "Agency", "Abbr")))
stopifnot(identical(names(govtbl),     c("State", "Agency", "Abbr")))
cat(sprintf("customabbr: %d rows\n", nrow(customabbr)))

govtbl <- rbind(govtbl, customabbr)
cat(sprintf("after rbind: %d rows\n", nrow(govtbl)))

# === 5. Clean up Abbr column, dedupe, drop orphaned no-abbr rows ===
govtbl$Abbr <- ifelse(is.na(govtbl$Abbr), NA,
  ifelse(nchar(govtbl$Abbr) == 0, NA,
    ifelse(substr(govtbl$Abbr, 1, 1) == "\b" &
             substr(govtbl$Abbr, nchar(govtbl$Abbr), nchar(govtbl$Abbr)) == "\b",
           substr(govtbl$Abbr, 2, nchar(govtbl$Abbr) - 1),
           govtbl$Abbr)))

# Natural form for hyphenated names: "National Central Bureau - Interpol" ->
# "National Central Bureau-Interpol", matching the curated table.
govtbl$Agency <- str_replace_all(govtbl$Agency, "\\s+-\\s+", "-")
govtbl$Abbr   <- str_replace_all(govtbl$Abbr,   "\\s+-\\s+", "-")

govtbl <- govtbl %>% distinct()

# If an agency has both no-Abbr and yes-Abbr rows, drop the no-Abbr orphans.
noabbr  <- govtbl %>% filter(is.na(Abbr) | nchar(Abbr) == 0)
yesabbr <- govtbl %>% filter(!is.na(Abbr) & nchar(Abbr) != 0)
noabbr  <- noabbr[!(noabbr$Agency %in% yesabbr$Agency), ]
govtbl  <- rbind(yesabbr, noabbr)

# Specific known disambiguator conflict: NRC also abbreviates other orgs.
govtbl <- govtbl[!(govtbl$Agency == "Nuclear Regulatory Commission" & govtbl$Abbr == "NRC"), ]
cat(sprintf("after dedup + orphan drop: %d rows\n", nrow(govtbl)))

# === 6. Validate: no two agencies can share the same Abbr ===
dups <- duplicated(na.omit(govtbl$Abbr))
if (sum(dups) > 0) {
  bad <- govtbl[govtbl$Abbr %in% na.omit(govtbl$Abbr)[dups], ]
  print(bad)
  stop("One or more abbreviations point to multiple agencies and cannot be disambiguated.")
}
cat("abbreviation uniqueness check passed\n")

# === 7. Add "California <Agency>" canonicals for California rows ===
# The prefixed name becomes the canonical and the bare name its alias, so
# "Department of Water Resources" in a plan resolves to "California Department
# of Water Resources". Abbreviations keep pointing at the bare name; step 4
# follows the chain (CARB -> Air Resources Board -> California Air Resources
# Board). One row per agency, however many abbreviations it has.
calif_dupl <- govtbl %>% filter(State == "California") %>%
  distinct(State, Agency) %>%
  mutate(Abbr = Agency, Agency = paste0("California ", Agency))
cat(sprintf("California prefix aliases to add: %d rows\n", nrow(calif_dupl)))

# === 8. Append the California-prefix canonicals ===
# Names stay in natural form; step 4's to_concat() does the underscore-joining.
govtbl <- rbind(govtbl, calif_dupl)
cat(sprintf("after California-prefix rbind: %d rows\n", nrow(govtbl)))

# === 9. Write output CSV (natural-format) ===
# Dictionary CSVs are kept in natural format (readable; easier to hand-curate
# and inspect). Step 4 applies textNet::clean_entities() at load time to
# normalize entity strings to match what step 3's spaCy parse produces.
fwrite(govtbl, OUT_CSV, na = "")
cat(sprintf("wrote %s (%d rows)\n", OUT_CSV, nrow(govtbl)))
print(table(govtbl$State, useNA = "ifany"))
