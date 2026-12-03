# analyze networks generated in previous steps of pipeline

library(textNet)
library(purrr)
library(igraph)
library(tidyverse)
library(ggraph)
library(gtsummary)

#uniplex networks 
uni_files <- list.files("tijuanabox/core_data/igraph_objects/uniplex", full.names = T)
uni_graphs <- lapply(uni_files, readRDS)
names <- str_extract(basename(uni_files), pattern = "(?<=extract_).+?(?=\\.RDS)")
names(uni_graphs) <- names
# record isolates before removing them
n_isolates <- sapply(uni_graphs, function(g) sum(degree(g) == 0))
# remove isolates (written back to the list)
uni_graphs <- lapply(uni_graphs, function(g) induced_subgraph(g, V(g)[degree(g) >= 1]))

names(uni_graphs)
# we have a Region_NA_2012, need to investigate that but for now moving along 


# ggraph(g, layout = "fr") +
#   geom_edge_link() +
#   geom_node_point(aes(color = entity_type, size = num_appearances),  alpha = 0.6)

# peep top nodes
top_nodes_all_networks <- list()
networks <- uni_graphs
for (i in seq_along(networks)) {
  g <- networks[[i]] 
  network_name <- names(networks)[[i]]
  deg <- degree(networks[[i]], mode = "all")
  # btw <- betweenness(g, directed = is.directed(g))
  # eig <- eigen_centrality(g)$vector
  node_names <- V(g)$name
  entity_type <- V(g)$entity_type
  
  # store as df per network
  nodes <- data.frame(
    network = network_name,
    node    = node_names,
    degree  = deg,
    node_type = entity_type,
    row.names = NULL) 
  
  # get top 30 
  top_nodes <- nodes %>%
    arrange(desc(degree)) %>%
    slice_head(n = 30)
  
  top_nodes_all_networks[[i]] <- top_nodes
}

top_nodes_df <- bind_rows(top_nodes_all_networks)


### descriptives
network_descriptives <- lapply(seq_along(networks), function(i) {
  g <- networks[[i]]
  deg <- degree(g)
  list(c(network = names(networks[i]),
         region = str_extract(names(networks[i]), ".*(?=_[^_]*$)"),
         year = str_extract(names(networks[i]), ".{4}$"),
         n_nodes = vcount(g),
         n_edges = ecount(g),
         density = edge_density(g),
         mean_degree = mean(deg),
         sd_degree = sd(deg),
         reciprocity = reciprocity(g),
         transitivity = transitivity(g),
         centralization = centr_degree(g)$centralization,
         path_length = mean_distance(g)
  ))})

descriptives_df <- bind_rows(network_descriptives) %>%
  mutate(across(n_nodes:path_length, as.numeric))

# but can't compare all of these to each other because different network sizes (eg path length affected by network size)

# playing with modularity 
# modularity is how strongly the network divides into clusters
# you detect communities first 
# then you determine how "good" that division is (this is modularity score)
# so high score means there is clearer community structure
# low score means less clear comms

mods <- list()
for (i in seq_along(networks)) {
  g <- networks[[i]]
  comms <- cluster_infomap(g, e.weights = E(g)$weight)
  
  mods[[i]] <- data.frame(
    network    = names(networks)[i],
    n_comms    = length(unique(membership(comms))),
    modularity = modularity(comms)
  )
}
mods_df <- bind_rows(mods)


# some starting places:
# Graph correlation
# Some sort of graph structural matching (correlation is dyadic, structure matching is more about substructures).
# Core–periphery
# Modularity
# Centralization measure
# Perhaps a brokerage measure

# correlation (dyadic)
# first have to make into adjacency matrices
adj_mat_nets <- lapply(networks, as_adjacency_matrix, sparse = FALSE)
# also have to give each graph same node set 
# just try for Region_01
R1nodes <- sort(unique(c(V(networks[[1]])$name, V(networks[[2]])$name)))
gcor(dat = adj_mat_nets, diag=FALSE, mode="digraph")




### summary statistics for the full set of networks ----------------------

descriptives_df <- descriptives_df %>%
  mutate(
    year = as.integer(year),
    n_isolates_removed = n_isolates[network],
    # largest weakly connected component, share of nodes
    pct_largest_comp = map_dbl(networks, ~ max(components(.x, mode = "weak")$csize) / vcount(.x))[network] * 100,
    n_self_loops = map_int(networks, ~ sum(which_loop(.x)))[network],
    mean_weight = map_dbl(networks, ~ mean(E(.x)$weight))[network],
    n_orgs = map_int(networks, ~ sum(V(.x)$entity_type == "ORG", na.rm = TRUE))[network],
    n_persons = map_int(networks, ~ sum(V(.x)$entity_type == "PERSON", na.rm = TRUE))[network]
  )

# entity types present (check the labels used above match)
table(unlist(lapply(networks, function(g) V(g)$entity_type)), useNA = "ifany")

# overall distribution across networks
descriptives_df %>%
  select(n_nodes, n_edges, density, mean_degree, reciprocity, transitivity,
         centralization, pct_largest_comp, n_isolates_removed) %>%
  tbl_summary(statistic = all_continuous() ~ "{median} ({p25}, {p75}) [{min}, {max}]")

# waves per region
waves_per_region <- descriptives_df %>%
  group_by(region) %>%
  summarise(n_waves = n(), years = paste(sort(year), collapse = ", "),
            max_gap = if (n() > 1) max(diff(sort(year))) else NA_integer_)
waves_per_region

# how many regions have 1, 2, 3+ waves (2+ eligible for TERGM)
count(waves_per_region, n_waves)

# year coverage
count(descriptives_df, year)

# within-region change over time (TERGM-eligible regions only)
tergm_regions <- waves_per_region %>% filter(n_waves >= 2) %>% pull(region)
descriptives_df %>%
  filter(region %in% tergm_regions) %>%
  arrange(region, year) %>%
  select(region, year, n_nodes, n_edges, density, mean_degree, reciprocity,
         transitivity, pct_largest_comp)

# plan size (pages, words) and document titles from the raw page-level parquet files
# (one file per document; file name starts with Region_XX_YYYY_)
pg_files <- list.files("tijuanabox/core_data/plan_txts_raw_pages",
                       pattern = "\\.parquet$", full.names = TRUE)
plan_docs <- map_dfr(pg_files, function(f) {
  pg <- arrow::read_parquet(f, col_select = c("page", "raw_text"))
  tibble(file = basename(f),
         pages = nrow(pg),
         words = sum(str_count(pg$raw_text, "\\S+")))
}) %>%
  mutate(
    network = str_extract(file, "^Region_[^_]+_[0-9]{4}"),
    title = file %>%
      str_remove("^Region_[^_]+_[0-9]{4}_") %>%
      str_remove("\\.parquet$") %>%
      URLdecode(),
    # normalized title: ignores case, spaces, underscores, hyphens, URL encoding
    key = str_replace_all(str_to_lower(title), "[^a-z0-9]+", "")
  )

# duplicate documents within a plan:
# (1) same normalized title, e.g. "Appendix_A" vs "Appendix A" (URL-encoded copies)
# (2) same page and word counts where one title contains the other
#     (copies that carry the plan folder name as a prefix)
plan_docs <- plan_docs %>%
  group_by(network, pages, words) %>%
  mutate(dup_key = if (n() > 1 && words[1] > 0) {
    shortest <- key[which.min(nchar(key))]
    if (all(str_detect(key, fixed(shortest)))) shortest else key
  } else key) %>%
  ungroup() %>%
  group_by(network, dup_key, pages) %>%
  mutate(is_duplicate = row_number() > 1) %>%
  ungroup()

# how many documents and pages were dropped as duplicates, by plan
plan_docs %>%
  group_by(network) %>%
  summarise(docs_dropped = sum(is_duplicate),
            pages_dropped = sum(pages[is_duplicate]),
            pages_total = sum(pages)) %>%
  filter(docs_dropped > 0)

plan_docs <- filter(plan_docs, !is_duplicate)

plan_pages <- plan_docs %>%
  group_by(network) %>%
  summarise(n_documents = n(), pages = sum(pages), words = sum(words), .groups = "drop")

plan_titles <- plan_docs %>%
  group_by(network) %>%
  summarise(titles = paste(title, collapse = " | "), .groups = "drop")

# consecutive wave pairs within each region (2+ waves)
# is the later plan a full new plan or a short supplement? judge by its size,
# in absolute terms and relative to the earlier plan
size_cols <- plan_pages %>%
  left_join(select(descriptives_df, network, n_nodes, n_edges), by = "network")

wave_pairs <- descriptives_df %>%
  filter(region %in% tergm_regions) %>%
  arrange(region, year) %>%
  group_by(region) %>%
  transmute(earlier = network, later = lead(network),
            year_earlier = year, year_later = lead(year)) %>%
  ungroup() %>%
  filter(!is.na(later)) %>%
  left_join(rename_with(size_cols, ~ paste0(.x, "_earlier"), -network),
            by = c("earlier" = "network")) %>%
  left_join(rename_with(size_cols, ~ paste0(.x, "_later"), -network),
            by = c("later" = "network")) %>%
  left_join(rename(plan_titles, titles_earlier = titles), by = c("earlier" = "network")) %>%
  left_join(rename(plan_titles, titles_later = titles), by = c("later" = "network")) %>%
  mutate(page_ratio  = pages_later / pages_earlier,
         word_ratio  = words_later / words_earlier,
         edge_ratio  = n_edges_later / n_edges_earlier,
         year_gap    = year_later - year_earlier)

# provisional cutoffs: set after looking at the distributions below
cut_page_ratio <- 0.5   # later plan at most half the earlier plan's pages
cut_pages_abs  <- 100   # or fewer than this many pages in absolute terms

wave_pairs <- wave_pairs %>%
  mutate(likely_type = case_when(
    is.na(page_ratio) ~ NA_character_,
    page_ratio <= cut_page_ratio | pages_later <= cut_pages_abs ~ "likely short supplement",
    TRUE ~ "likely full plan"
  ))

# distributions of the size measures
wave_pairs %>%
  select(pages_later, page_ratio, word_ratio, edge_ratio) %>%
  summary()

wave_pairs %>%
  select(pages_later, page_ratio, word_ratio, edge_ratio) %>%
  pivot_longer(everything(), names_to = "measure", values_to = "value") %>%
  ggplot(aes(value)) +
  geom_histogram(bins = 20) +
  scale_x_log10() +
  facet_wrap(~ measure, scales = "free")

# later vs earlier plan length; points below the diagonal are shorter than their predecessor
ggplot(wave_pairs, aes(pages_earlier, pages_later, color = likely_type)) +
  geom_abline(slope = 1, intercept = 0, linetype = "dotted") +
  geom_abline(slope = cut_page_ratio, intercept = 0, linetype = "dashed") +
  geom_hline(yintercept = cut_pages_abs, linetype = "dashed") +
  geom_point(alpha = 0.7) +
  scale_x_log10() +
  scale_y_log10()

count(wave_pairs, likely_type)

# smallest later plans, to check against the actual documents
wave_pairs %>%
  arrange(page_ratio) %>%
  select(region, year_earlier, year_later, year_gap, pages_earlier, pages_later,
         page_ratio, word_ratio, docs_later = n_documents_later, likely_type,
         titles_later)

# one row per later-plan document for pairs flagged as short supplements
wave_pairs %>%
  filter(likely_type == "likely short supplement") %>%
  select(region, year_later, pages_later, page_ratio, titles_later) %>%
  separate_longer_delim(titles_later, delim = " | ") %>%
  arrange(region, year_later)


# density and node count over time, TERGM-eligible regions
tergm_long <- descriptives_df %>%
  filter(region %in% tergm_regions) %>%
  select(region, year, n_nodes, density) %>%
  pivot_longer(c(n_nodes, density), names_to = "measure", values_to = "value") %>%
  mutate(measure = recode(measure, n_nodes = "Number of nodes", density = "Density"))

for (m in unique(tergm_long$measure)) {
  p <- ggplot(filter(tergm_long, measure == m), aes(year, value)) +
    geom_line() +
    geom_point() +
    facet_wrap(~ region, scales = "free_y") +
    labs(x = NULL, y = m)
  print(p)
  ggsave(paste0("output/", tolower(gsub(" ", "_", m)), "_over_time.png"),
         p, width = 12, height = 12, dpi = 150)
}

# composition of top nodes by type across networks
top_nodes_df %>% count(node_type, sort = TRUE)

# save
write_csv(descriptives_df, "output/network_descriptives.csv")
write_csv(wave_pairs, "output/wave_pairs_classification.csv")




# let's now play around with the different grant rounds timing 
# 2002: Prop 50, initial grant round, mostly for planning 2005-2008
# 2006: Prop 84, planning and implementation grant round 2011-2015
# 2014: prop 1, DAC grants 2016 - ?, project implementation grants 2019-2022

# it would be cool to see if DAC, tribal, and nonprofit nodes became more central or something like that post-2014
# pre-2005
# 2005-2008
# 2009-2010 (probably these should go in the earlier group)
# 2011-2015
# 2016 - 2018
# 2019 - 2022

# create histogram of years and how many networks we have per year, colored by whether it was a first, second, or third+ version of a plan

net_years <- tibble(
  network = names(networks),
  year = as.integer(str_extract(names(networks), ".{4}$"))
) |>
  mutate(
    period = cut(
      year,
      breaks = c(-Inf, 2004, 2008, 2010, 2015, 2018, Inf),
      labels = c("pre-2005", "2005-2008", "2009-2010", "2011-2015", "2016-2018", "2019-2022"),
      right = TRUE
    )
  ) |>
  mutate(region = str_extract(network, ".*(?=_[^_]*$)")) |>
  group_by(region) |>
  # plan order within region, by year
  mutate(
    plan_num = dense_rank(year),
    plan_order = factor(
      case_when(plan_num == 1 ~ "1st", plan_num == 2 ~ "2nd", TRUE ~ "3rd+"),
      levels = c("1st", "2nd", "3rd+")
    )
  ) |>
  ungroup()

ggplot(net_years, aes(x = factor(year), fill = plan_order)) +
  geom_bar() +
  facet_wrap(~ period, scales = "free_x") +
  labs(x = "Year", y = "Number of networks")

# number of regions with 1, 2, or 3+ plans
net_years |>
  distinct(region, year) |>
  count(region, name = "n_plans") |>
  mutate(n_plans = factor(if_else(n_plans >= 3, "3+", as.character(n_plans)),
                          levels = c("1", "2", "3+"))) |>
  count(n_plans) |>
  ggplot(aes(n_plans, n)) +
  geom_col() +
  geom_text(aes(label = n), vjust = -0.3) +
  labs(x = "Number of plans", y = "Number of regions")





