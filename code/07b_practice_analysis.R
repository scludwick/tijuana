# practice on a network I know didn't have a duplicate

library(network)
library(sna)
library(dplyr)
library(purrr)

# Region_16: 3 waves (2008, 2014, 2019)
r16_full <- tergm_nets[["Region_16"]]

# Drop isolates within each wave: keep nodes with at least one tie
drop_isolates <- function(net) {
  el <- as.matrix(net, matrix.type = "edgelist")
  keep <- sort(unique(c(el)))
  get.inducedSubgraph(net, v = keep)
}
r16 <- map(r16_full, drop_isolates)

# Compare structure across waves (active nodes only)
r16_summary <- imap_dfr(r16, \(net, year) {
  tibble(
    year        = as.integer(year),
    nodes       = network.size(net),
    edges       = network.edgecount(net),
    density     = network.density(net),
    reciprocity = grecip(net, measure = "edgewise")
  )
})

r16_summary

# Edge persistence between consecutive waves
# Edges are keyed by vertex names, since node sets now differ by wave
edge_keys <- function(net) {
  el <- as.matrix(net, matrix.type = "edgelist")
  nm <- network.vertex.names(net)
  paste(nm[el[, 1]], nm[el[, 2]])
}
keys <- map(r16, edge_keys)
yrs  <- names(keys)

r16_persistence <- tibble(from = head(yrs, -1), to = tail(yrs, -1)) |>
  mutate(
    edges_from  = map_int(from, \(y) length(keys[[y]])),
    persisted   = map2_int(from, to, \(a, b) length(intersect(keys[[a]], keys[[b]]))),
    # share of earlier edges still present in the later wave
    persistence = persisted / edges_from,
    jaccard     = map2_dbl(from, to, \(a, b) {
      length(intersect(keys[[a]], keys[[b]])) / length(union(keys[[a]], keys[[b]]))
    })
  )

r16_persistence

# Participant turnover: in how many waves does each active node appear?
active_names <- map(r16, network.vertex.names)

r16_waves_present <- tibble(node = unique(unlist(active_names))) |>
  mutate(n_waves = map_int(node, \(x) sum(map_lgl(active_names, \(nm) x %in% nm))))

# Number of active nodes by number of waves present
r16_waves_present |>
  count(n_waves)

# Which specific waves, for nodes present in only some
r16_waves_present |>
  mutate(pattern = map_chr(node, \(x) {
    paste(names(active_names)[map_lgl(active_names, \(nm) x %in% nm)], collapse = "+")
  })) |>
  count(pattern)

# Top node sets, 2014 vs 2019 (2008 plan is incomplete)
# Top 30 by total degree, matching 07_network_descriptives.R
n_top <- 30

node_degrees <- function(net, year) {
  tibble(
    year   = year,
    node   = network.vertex.names(net),
    entity_type = get.vertex.attribute(net, "entity_type"),
    degree = sna::degree(net, gmode = "digraph", cmode = "freeman")
  )
}
deg_14_19 <- imap_dfr(r16[c("2014", "2019")], \(net, y) node_degrees(net, y))

top_14_19 <- deg_14_19 |>
  group_by(year) |>
  arrange(desc(degree), .by_group = TRUE) |>
  slice_head(n = n_top) |>
  ungroup()

top_sets <- split(top_14_19$node, top_14_19$year)

# Overlap of the two top sets
r16_top_overlap <- tibble(
  n_shared = length(intersect(top_sets[["2014"]], top_sets[["2019"]])),
  jaccard  = n_shared / length(union(top_sets[["2014"]], top_sets[["2019"]]))
)
r16_top_overlap

# Side by side: degree in each wave for any node in either top set
r16_top_compare <- deg_14_19 |>
  filter(node %in% unlist(top_sets)) |>
  tidyr::pivot_wider(
    id_cols = c(node, entity_type),
    names_from = year, values_from = degree, names_prefix = "deg_"
  ) |>
  mutate(
    in_top_2014 = node %in% top_sets[["2014"]],
    in_top_2019 = node %in% top_sets[["2019"]]
  ) |>
  arrange(desc(in_top_2014 & in_top_2019), desc(pmax(deg_2014, deg_2019, na.rm = TRUE)))

r16_top_compare

# Integration measures, 2014 vs 2019
# Treated as undirected and simplified (no loops/multi-edges); active nodes only.
# igraph:: is explicit because sna masks some igraph function names.
to_igraph_undirected <- function(net) {
  el <- as.matrix(net, matrix.type = "edgelist")
  nm <- network.vertex.names(net)
  g  <- igraph::graph_from_data_frame(
    data.frame(from = nm[el[, 1]], to = nm[el[, 2]]),
    directed = TRUE,
    vertices = data.frame(name = nm)
  )
  igraph::simplify(igraph::as.undirected(g, mode = "collapse"))
}

integration_measures <- function(g) {
  comp <- igraph::components(g)
  big  <- igraph::induced_subgraph(g, which(comp$membership == which.max(comp$csize)))
  tibble(
    nodes            = igraph::vcount(g),
    edges            = igraph::ecount(g),
    n_components     = comp$no,
    lcc_nodes        = max(comp$csize),
    lcc_share        = max(comp$csize) / igraph::vcount(g),
    avg_path_lcc     = igraph::mean_distance(big, directed = FALSE),
    diameter_lcc     = igraph::diameter(big, directed = FALSE),
    transitivity     = igraph::transitivity(g, type = "global"),
    degree_centr     = igraph::centr_degree(g, loops = FALSE)$centralization,
    betweenness_centr = igraph::centr_betw(g, directed = FALSE)$centralization
  )
}

r16_integration <- imap_dfr(
  r16[c("2014", "2019")],
  \(net, y) bind_cols(tibble(year = as.integer(y)), integration_measures(to_igraph_undirected(net)))
)

r16_integration
