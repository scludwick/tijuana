## let's see how some "integration" measures change over subsequent grant rounds 
## for each region__year, let's calculate the largest component share, average path length, transitivity, betweenness centralization, and degree centralization
## then let's examine overall patterns, e.g., does "integration" increase with each subsequent plan?

library(igraph)
library(tidyverse)

uni_files <- list.files("tijuanabox/core_data/igraph_objects/uniplex", full.names = TRUE)
nets <- lapply(uni_files, readRDS)
names(nets) <- str_extract(basename(uni_files), "(?<=extract_).+?(?=\\.RDS)")

# drop isolates, as in 07_network_descriptives.R
nets <- lapply(nets, function(g) induced_subgraph(g, V(g)[igraph::degree(g) >= 1]))

# integration measures are computed on the undirected, simple version of each network
integration_measures <- function(g) {
  u <- as.undirected(g, mode = "collapse") |>
    igraph::simplify(remove.multiple = TRUE, remove.loops = TRUE)
  comp <- igraph::components(u)
  giant <- induced_subgraph(u, which(comp$membership == which.max(comp$csize)))
  tibble(
    n_nodes = vcount(u),
    pct_largest_comp = max(comp$csize) / vcount(u),
    # average path length within the largest component (finite for all pairs)
    avg_path_length = mean_distance(giant, directed = FALSE),
    transitivity = transitivity(u, type = "global"),
    betweenness_centralization = centr_betw(u, directed = FALSE)$centralization,
    degree_centralization = centr_degree(u, loops = FALSE)$centralization
  )
}

integration_df <- imap_dfr(nets, ~ bind_cols(tibble(network = .y), integration_measures(.x))) |>
  mutate(
    region = str_extract(network, ".*(?=_[^_]*$)"),
    year = as.integer(str_extract(network, ".{4}$"))
  ) |>
  group_by(region) |>
  mutate(
    n_waves = n(),
    plan_num = dense_rank(year)
  ) |>
  ungroup()

measures <- c("pct_largest_comp", "avg_path_length", "transitivity",
              "betweenness_centralization", "degree_centralization")

integration_long <- integration_df |>
  pivot_longer(all_of(measures), names_to = "measure", values_to = "value")

## overall patterns ------------------------------------------------------

# distribution of each measure by plan order
integration_long |>
  mutate(plan_order = factor(pmin(plan_num, 3), labels = c("1st", "2nd", "3rd+"))) |>
  ggplot(aes(plan_order, value)) +
  geom_boxplot(outlier.shape = NA) +
  geom_jitter(width = 0.15, alpha = 0.4) +
  facet_wrap(~ measure, scales = "free_y")

# trajectories within region (regions with 2+ plans)
integration_long |>
  filter(n_waves >= 2) |>
  ggplot(aes(plan_num, value, group = region)) +
  geom_line(alpha = 0.4) +
  geom_point(alpha = 0.5) +
  facet_wrap(~ measure, scales = "free_y")

# within-region change from each region's first plan to its last
change_df <- integration_long |>
  filter(n_waves >= 2) |>
  group_by(region, measure) |>
  arrange(plan_num, .by_group = TRUE) |>
  summarise(first = first(value), last = last(value), change = last - first, .groups = "drop")

change_df |>
  group_by(measure) |>
  summarise(n_regions = n(), mean_change = mean(change), median_change = median(change),
            n_increase = sum(change > 0), n_decrease = sum(change < 0))

# does integration rise with plan number? region random intercepts account for repeated
# plans per region; log(n_nodes) adjusts for network size, which drives several measures
library(lme4)

plan_models <- integration_long |>
  filter(n_waves >= 2) |>
  group_by(measure) |>
  group_map(~ lmer(value ~ plan_num + log(n_nodes) + (1 | region), data = .x)) |>
  set_names(measures[order(measures)])

imap_dfr(plan_models, ~ {
  co <- summary(.x)$coefficients["plan_num", ]
  tibble(measure = .y, estimate = co["Estimate"], se = co["Std. Error"], t = co["t value"],
         ci_low = estimate - 1.96 * se, ci_high = estimate + 1.96 * se)
})

write_csv(integration_df, "output/network_integration_measures.csv")


## sensitivity: exclude unusually short later plans ----------------------
# same size rule as 07_network_descriptives.R: a later plan is a "likely short supplement"
# if it has <= 50% of the earlier plan's pages or <= 100 pages (after removing duplicate documents)
cut_page_ratio <- 0.5
cut_pages_abs  <- 100

pg_files <- list.files("tijuanabox/core_data/plan_txts_raw_pages", pattern = "\\.parquet$", full.names = TRUE)
plan_docs <- map_dfr(pg_files, function(f) {
  pg <- arrow::read_parquet(f, col_select = c("page", "raw_text"))
  tibble(file = basename(f), pages = nrow(pg), words = sum(str_count(pg$raw_text, "\\S+")))
}) |>
  mutate(
    network = str_extract(file, "^Region_[^_]+_[0-9]{4}"),
    title = file |> str_remove("^Region_[^_]+_[0-9]{4}_") |> str_remove("\\.parquet$") |> URLdecode(),
    key = str_replace_all(str_to_lower(title), "[^a-z0-9]+", "")
  ) |>
  group_by(network, pages, words) |>
  mutate(dup_key = if (n() > 1 && words[1] > 0) {
    shortest <- key[which.min(nchar(key))]
    if (all(str_detect(key, fixed(shortest)))) shortest else key
  } else key) |>
  ungroup() |>
  group_by(network, dup_key, pages) |>
  mutate(is_duplicate = row_number() > 1) |>
  ungroup() |>
  filter(!is_duplicate)

plan_pages <- plan_docs |>
  group_by(network) |>
  summarise(pages = sum(pages), .groups = "drop")

# plans flagged short relative to the preceding plan in the same region
short_plans <- integration_df |>
  left_join(plan_pages, by = "network") |>
  arrange(region, year) |>
  group_by(region) |>
  mutate(page_ratio = pages / lag(pages)) |>
  ungroup() |>
  filter(!is.na(page_ratio), page_ratio <= cut_page_ratio | pages <= cut_pages_abs) |>
  pull(network)

length(short_plans)

# refit, dropping short plans; regions must still have 2+ plans
integration_long_trim <- integration_long |>
  filter(!network %in% short_plans) |>
  group_by(region, measure) |>
  filter(n() >= 2) |>
  ungroup()

n_distinct(integration_long_trim$region)

plan_models_trim <- integration_long_trim |>
  group_by(measure) |>
  group_map(~ lmer(value ~ plan_num + log(n_nodes) + (1 | region), data = .x)) |>
  set_names(sort(measures))

imap_dfr(plan_models_trim, ~ {
  co <- summary(.x)$coefficients["plan_num", ]
  tibble(measure = .y, estimate = co["Estimate"], se = co["Std. Error"], t = co["t value"],
         ci_low = estimate - 1.96 * se, ci_high = estimate + 1.96 * se)
})


## integration by grant-round period -------------------------------------
# 2005-2010 (Prop 50 planning), 2011-2015 (Prop 84), 2016-2022 (Prop 1)
integration_df <- integration_df |>
  mutate(period = cut(year, c(-Inf, 2010, 2015, Inf),
                      labels = c("2005-2010", "2011-2015", "2016-2022")))

integration_df |>
  group_by(period) |>
  summarise(n_plans = n(), n_regions = n_distinct(region), across(all_of(measures), median))

integration_long_p <- integration_df |>
  pivot_longer(all_of(measures), names_to = "measure", values_to = "value")

ggplot(integration_long_p, aes(period, value)) +
  geom_boxplot(outlier.shape = NA) +
  geom_jitter(width = 0.15, alpha = 0.4) +
  facet_wrap(~ measure, scales = "free_y")

# all plans (single-plan regions contribute via the random intercept);
# size-adjusted period contrasts relative to 2005-2010, plus a joint likelihood-ratio test
period_fits <- map(set_names(measures), function(m) {
  d <- filter(integration_long_p, measure == m)
  list(full = lmer(value ~ period + log(n_nodes) + (1 | region), data = d, REML = FALSE),
       null = lmer(value ~ log(n_nodes) + (1 | region), data = d, REML = FALSE))
})

imap_dfr(period_fits, function(f, m) {
  co <- summary(f$full)$coefficients
  co <- co[grepl("^period", rownames(co)), , drop = FALSE]
  tibble(measure = m, contrast = sub("^period", "", rownames(co)) |> paste("vs 2005-2010"),
         estimate = co[, "Estimate"], se = co[, "Std. Error"],
         ci_low = estimate - 1.96 * se, ci_high = estimate + 1.96 * se,
         lrt_p = anova(f$null, f$full)$`Pr(>Chisq)`[2])
})


## period comparison excluding short later plans -------------------------
# short_plans is defined in the sensitivity section above
integration_long_p_trim <- filter(integration_long_p, !network %in% short_plans)

integration_long_p_trim |>
  distinct(network, period, region) |>
  group_by(period) |>
  summarise(n_plans = n(), n_regions = n_distinct(region))

period_fits_trim <- map(set_names(measures), function(m) {
  d <- filter(integration_long_p_trim, measure == m)
  list(full = lmer(value ~ period + log(n_nodes) + (1 | region), data = d, REML = FALSE),
       null = lmer(value ~ log(n_nodes) + (1 | region), data = d, REML = FALSE))
})

imap_dfr(period_fits_trim, function(f, m) {
  co <- summary(f$full)$coefficients
  co <- co[grepl("^period", rownames(co)), , drop = FALSE]
  tibble(measure = m, contrast = paste(sub("^period", "", rownames(co)), "vs 2005-2010"),
         estimate = co[, "Estimate"], se = co[, "Std. Error"],
         ci_low = estimate - 1.96 * se, ci_high = estimate + 1.96 * se,
         lrt_p = anova(f$null, f$full)$`Pr(>Chisq)`[2])
})
