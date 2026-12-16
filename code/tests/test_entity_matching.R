# test_entity_matching.R — fixture checks for the entity-matching rules.
# Plain stopifnot-style script (no testthat). Run from the repo root:
#   Rscript code/tests/test_entity_matching.R
# Exits non-zero on the first failure, printing which expectation broke.

suppressPackageStartupMessages(library(data.table))
source("code/utils.R")
source("code/entity_matching.R")

fails <- 0L
check <- function(ok, msg) {
  if (isTRUE(ok)) cat("  ok   ", msg, "\n") else { cat("  FAIL ", msg, "\n"); fails <<- fails + 1L }
}

cat("== normalize_name_key ==\n")
check(normalize_name_key("propositions_84_and") == "propositions_84", "dangling 'and' stripped")
check(normalize_name_key("clark_s_peak") == normalize_name_key("clarks_peak"), "possessive folded")
check(normalize_name_key("U_S_Army") == "us_army", "initialism folded")
check(normalize_name_key("the_Authority") == "authority", "leading 'the' stripped")
check(normalize_name_key("A_&_B") == normalize_name_key("a_and_b"), "& = and")
check(normalize_name_key("county_of_x") != normalize_name_key("x_county"), "word order kept")

cat("== hard_block ==\n")
tk <- function(x) name_tokens(normalize_name_key(x))[[1]]
check(identical(hard_block(tk("state_highway_4"), tk("state_highway_43")), "id_token"), "highway numbers")
check(identical(hard_block(tk("regional_water_quality_control_board_1"),
                           tk("regional_water_quality_control_board_2")), "id_token"), "RWQCB numbers")
check(identical(hard_block(tk("north_fork_x_river"), tk("south_fork_x_river")), "direction"), "north/south")
check(identical(hard_block(tk("appendix_a"), tk("appendix_b")), "id_token"), "appendix letters")
check(identical(hard_block(tk("kings_river"), tk("kings_river"), "ORG", "PLACE"), "type_family"), "type family")
check(is.na(hard_block(tk("state_water_resouces_control_board"),
                       tk("state_water_resources_control_board"))), "typo pair not blocked")

check(is.na(typo_side(c("sierran"), c("sierras"), 1, 5,
                      list(known = "sierras", common = character(0), place = character(0),
                           has_hunspell = FALSE))), "final-letter difference is not a typo")
check(is.na(typo_side(c("sierra"), c("sierran"), 5, 1,
                      list(known = "sierra", common = character(0), place = character(0),
                           has_hunspell = FALSE))), "extra final letter is not a typo")
check(is.na(typo_side(c("ccc", "fcwcd"), c("ccc", "fwwcd"), 1, 5,
                      list(known = "fwwcd", common = character(0), place = character(0),
                           has_hunspell = FALSE))), "acronyms are not spell-checked")
check(is_gsa_member_alias("County_of_Monterey", "County_of_Monterey_GSA"), "GSA member alias detected")
check(!is_gsa_member_alias("Zone_7", "Zone_7_Water_Agency"), "short-name alias kept")

cat("== generic ==\n")
check(all(is_generic_name(c("project", "regional_board", "participating_agencies", "rwmg", "we"))),
      "generics flagged")
check(!any(is_generic_name(c("placer_county_water_agency", "regional_board_1", "california"))),
      "named entities not generic")
check(!is_generic_name("state_water_board", dict_keys = "state_water_board"), "dict surface not generic")

cat("== region fixture ==\n")
dict <- build_dict_index()
wk   <- load_word_knowledge(dict$tokens)
fx <- data.table(
  name = c("state_water_resources_control_board", "state_water_resouces_control_board",
           "proposition_84", "propositions_84_and",
           "clarks_peak", "clark_s_peak",
           "water_infrastructure_improvement_for_the_nation_act",
           "water_infrastructure_improvements_for_the_nation_act",
           "city_of_eureka", "city_of_yreka",
           "state_highway_4", "state_highway_43",
           "regional_water_quality_control_board_1", "regional_water_quality_control_board_2",
           "north_fork_feather_river", "south_fork_feather_river",
           "colorado", "colorado_river_funding_area_disadvantaged_communities_needs_assessment",
           "water_resources_association_of_yolo_county",
           "water_resources_association_of_yolo_county_technical_committee",
           "yolo_county_public_works", "yolo_county_public_works_advisory_board",
           "memorandum_of_understanding_mou", "mou_memorandum_of_understanding",
           "project", "projects",
           "county_of_el_dorado", "el_dorado_county", "el_dorado_county_water_agency",
           "placer_county_program", "placer_county"),
  family = c("ORG", "ORG", "LAW", "LAW", "PLACE", "PLACE", "LAW", "LAW", "ORG", "ORG",
             "PLACE", "PLACE", "ORG", "ORG", "PLACE", "PLACE", "PLACE", "ORG",
             "ORG", "ORG", "ORG", "ORG", "LAW", "LAW", "ORG", "ORG",
             "ORG", "ORG", "ORG", "ORG", "ORG"),
  apps = c(500, 2, 300, 1, 5, 3, 4, 2, 10, 8, 6, 4, 9, 9, 7, 7, 20, 1, 30, 3, 12, 2, 5, 2, 900, 400,
           4, 40, 15, 3, 50))
nm <- prepare_names(fx, wk, dict)
pr <- generate_pairs(nm, wk)
rule_of <- function(x, y) {
  ia <- match(x, nm$name); ib <- match(y, nm$name)
  r <- pr[(pr$a == ia & pr$b == ib) | (pr$a == ib & pr$b == ia)]
  if (nrow(r)) paste(r$tier, r$rule) else "none"
}
show <- function(x, y) sprintf("%s ~ %s -> %s", x, y, rule_of(x, y))

# must merge (auto)
for (p in list(c("state_water_resources_control_board", "state_water_resouces_control_board"),
               c("clarks_peak", "clark_s_peak"),
               c("county_of_el_dorado", "el_dorado_county"))) {
  check(grepl("^auto", rule_of(p[1], p[2])), show(p[1], p[2]))
}
# should be offered for review (plural / word order), never auto.
# "propositions_84_and" comes from "Propositions 84 and 1E" (two laws), so
# it is a review case, not an automatic merge into proposition_84.
check(grepl("^review plural", rule_of("proposition_84", "propositions_84_and")),
      "propositions_84_and -> review")
check(grepl("^review", rule_of("water_infrastructure_improvement_for_the_nation_act",
                               "water_infrastructure_improvements_for_the_nation_act")),
      "WIIN act plural -> review")
check(grepl("^review word_order", rule_of("memorandum_of_understanding_mou",
                                          "mou_memorandum_of_understanding")), "MOU word order -> review")
# must NOT merge or even be proposed
for (p in list(c("city_of_eureka", "city_of_yreka"),
               c("state_highway_4", "state_highway_43"),
               c("regional_water_quality_control_board_1", "regional_water_quality_control_board_2"),
               c("north_fork_feather_river", "south_fork_feather_river"),
               c("colorado", "colorado_river_funding_area_disadvantaged_communities_needs_assessment"),
               c("project", "projects"),
               c("el_dorado_county", "el_dorado_county_water_agency"),
               c("placer_county", "placer_county_program"))) {
  check(rule_of(p[1], p[2]) == "none", show(p[1], p[2]))
}
# subunits -> parent link
check(rule_of("water_resources_association_of_yolo_county",
              "water_resources_association_of_yolo_county_technical_committee") == "parent subunit",
      "WRA technical committee -> parent")
check(rule_of("yolo_county_public_works", "yolo_county_public_works_advisory_board") == "parent subunit",
      "Public Works advisory board -> parent")

cat("== clustering ==\n")
auto <- pr[tier == "auto"]
cl <- cluster_names(nm, auto)$cluster
same <- function(x, y) cl[match(x, nm$name)] == cl[match(y, nm$name)]
check(same("state_water_resources_control_board", "state_water_resouces_control_board"), "SWRCB typo clustered")
check(!same("city_of_eureka", "city_of_yreka"), "eureka/yreka separate")
canon <- pick_canonical(nm, cl)
check(canon[match("state_water_resouces_control_board", nm$name)] == "state_water_resources_control_board",
      "canonical is the common spelling")
nmrg <- data.table(a = match("clarks_peak", nm$name), b = match("clark_s_peak", nm$name))
cl2 <- cluster_names(nm, auto, no_merge = nmrg)$cluster
check(cl2[nmrg$a] != cl2[nmrg$b], "no_merge override splits an auto pair")

cat(sprintf("\n%d failure(s)\n", fails))
if (fails > 0L) quit(status = 1L)
