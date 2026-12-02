# =============================================================================
# 03_robustness.R
# How robust is the index? Measurement checks for the "Methods and robustness"
# page. Uses only the processed outputs of 02_build_index.R and base R, dplyr,
# and sf (no extra packages).
#
#   1. Sensitivity to the weights: re-score with 1,000 random weightings and
#      count how often each neighbourhood is flagged as a priority area.
#   2. Leave one indicator out: how much does the ranking change?
#   3. Missing low-income data: how the 40 neighbourhoods without a published
#      low-income figure (including First Nations reserves) would score under
#      different assumptions.
#   4. Agreement with Statistics Canada's index: weighted kappa on quintiles.
#   5. Spatial clustering: global and local Moran's I (LISA hotspots).
#   6. People in priority areas: older adults and people living alone.
#   7. Green cover gap: slope and relative index of inequality, and the
#      difference after allowing for population density, with confidence
#      intervals from a bootstrap that resamples CHSAs.
#
# Input:  data/processed/vch_da_index.gpkg
# Output: data/processed/robustness_da.csv
#         data/processed/robustness_summary.rds
#
# Run from the project root. Takes a minute or two.
# =============================================================================

library(here)
library(dplyr)
library(readr)
library(sf)

set.seed(2021)
out_dir <- here("data", "processed")

da  <- st_read(here("data", "processed", "vch_da_index.gpkg"), quiet = TRUE) |>
  st_transform(3005)   # BC Albers, metres, for areas and neighbours
idx <- filter(da, as.logical(in_index))

ind_cols  <- c("pct_65plus", "pct_alone", "pct_lowinc", "pct_renter", "pct_nolang")
ind_names <- c("Aged 65 and over", "One-person households", "Low income",
               "Renter households", "No English or French")
rank_mat  <- as.matrix(st_drop_geometry(idx)[paste0("rank_", ind_cols)])

score_with <- function(w, ranks = rank_mat) {
  W <- matrix(w, nrow(ranks), length(w), byrow = TRUE)
  rowSums(ranks * W, na.rm = TRUE) / rowSums((!is.na(ranks)) * W)
}

fvc_low_cut <- quantile(idx$fvc_pct, 1 / 3, na.rm = TRUE)
low_veg     <- coalesce(idx$fvc_pct <= fvc_low_cut, FALSE)
is_priority <- function(s) ntile(s, 5) == 5 & low_veg

base_score    <- score_with(rep(0.2, 5))
base_priority <- is_priority(base_score)
if (!all(base_priority == as.logical(idx$priority))) {
  warning("Recomputed priority flags differ from 02_build_index.R")
}

# ---- 1. Random weights ------------------------------------------------------
n_runs <- 1000
hits <- numeric(nrow(idx))
for (r in seq_len(n_runs)) {
  w <- rgamma(5, shape = 1)      # random weights that sum to 1 (Dirichlet)
  hits <- hits + is_priority(score_with(w / sum(w)))
}
share_priority <- hits / n_runs

tier <- case_when(
  base_priority & share_priority >= 0.8 ~ "Robust priority",
  base_priority                         ~ "Priority, sensitive to weights",
  TRUE                                  ~ NA_character_
)

weights_summary <- list(
  n_runs            = n_runs,
  n_priority        = sum(base_priority),
  n_robust          = sum(tier == "Robust priority", na.rm = TRUE),
  n_sensitive       = sum(tier == "Priority, sensitive to weights", na.rm = TRUE),
  pct_half_or_more  = 100 * mean(share_priority[base_priority] >= 0.5),
  n_ever            = sum(share_priority > 0)
)

# ---- 2. Leave one indicator out -------------------------------------------
leave_one_out <- tibble(
  indicator = ind_names,
  rho = sapply(1:5, function(j) {
    w <- rep(0.25, 5); w[j] <- 0
    cor(score_with(w), base_score, method = "spearman")
  }),
  pct_priority_kept = sapply(1:5, function(j) {
    w <- rep(0.25, 5); w[j] <- 0
    100 * mean(is_priority(score_with(w))[base_priority])
  })
)

# ---- 3. Missing low-income data -------------------------------------------
miss_li <- is.na(rank_mat[, "rank_pct_lowinc"])
missing_scenarios <- lapply(c(NA, 0.5, 0.75, 0.9), function(fill) {
  ranks <- rank_mat
  if (!is.na(fill)) ranks[miss_li, "rank_pct_lowinc"] <- fill
  q <- ntile(score_with(rep(0.2, 5), ranks), 5)[miss_li]
  tibble(assumption = if (is.na(fill)) "Scored on the other four indicators (current)"
                      else sprintf("Low income at the %dth percentile", round(100 * fill)),
         top_two_fifths = sum(q >= 4),
         bottom_two_fifths = sum(q <= 2))
}) |> bind_rows()

missing_summary <- list(
  n_missing   = sum(miss_li),
  pop_missing = sum(idx$pop_total[miss_li], na.rm = TRUE),
  chsas       = st_drop_geometry(idx)[miss_li, ] |>
                  count(chsa_name, sort = TRUE),
  scenarios   = missing_scenarios
)

# ---- 4. Agreement with the CISV: weighted kappa -----------------------------
weighted_kappa <- function(a, b, k = 5) {
  tab <- table(factor(a, 1:k), factor(b, 1:k))
  p   <- tab / sum(tab)
  W   <- 1 - abs(outer(1:k, 1:k, "-")) / (k - 1)   # linear weights
  po  <- sum(W * p)
  pe  <- sum(W * outer(rowSums(p), colSums(p)))
  (po - pe) / (1 - pe)
}
# Compare quintiles within VCH, so both indices are on the same footing
ok <- !is.na(idx$cisv_score)
q_svi  <- ntile(idx$svi_score[ok], 5)
q_cisv <- ntile(idx$cisv_score[ok], 5)
kappa_est  <- weighted_kappa(q_svi, q_cisv)
kappa_boot <- replicate(1000, {
  i <- sample(seq_along(q_svi), replace = TRUE)
  weighted_kappa(q_svi[i], q_cisv[i])
})
agreement <- list(
  n          = sum(ok),
  kappa      = c(estimate = kappa_est, quantile(kappa_boot, c(0.025, 0.975), names = FALSE)),
  pct_same   = 100 * mean(q_svi == q_cisv),
  pct_within = 100 * mean(abs(q_svi - q_cisv) <= 1)
)

# ---- 5. Spatial clustering: Moran's I and LISA -------------------------------
nb  <- st_touches(idx)                      # neighbours share a border or corner
z   <- (base_score - mean(base_score)) / sd(base_score)
lag <- sapply(nb, function(j) if (length(j)) mean(z[j]) else NA_real_)
has_nb <- !is.na(lag)

moran_I <- sum(z[has_nb] * lag[has_nb]) / sum(z[has_nb]^2)
moran_sims <- replicate(999, {
  zp <- sample(z)
  lp <- sapply(nb, function(j) if (length(j)) mean(zp[j]) else NA_real_)
  sum(zp[has_nb] * lp[has_nb]) / sum(zp[has_nb]^2)
})
moran_p <- (sum(moran_sims >= moran_I) + 1) / (length(moran_sims) + 1)

# Local Moran's I with conditional permutation (999 draws per neighbourhood)
local_I <- z * lag
lisa_p <- sapply(seq_along(z), function(i) {
  k <- length(nb[[i]])
  if (k == 0) return(NA_real_)
  sims <- z[i] * replicate(999, mean(sample(z[-i], k)))
  (sum(abs(sims) >= abs(local_I[i])) + 1) / 1000
})
lisa_cluster <- case_when(
  is.na(lisa_p) | lisa_p >= 0.05 ~ "Not significant",
  z > 0 & lag > 0 ~ "High-high (hotspot)",
  z < 0 & lag < 0 ~ "Low-low",
  TRUE            ~ "Outlier"
)
clustering <- list(
  moran_I     = moran_I,
  moran_p     = moran_p,
  n_hotspot   = sum(lisa_cluster == "High-high (hotspot)"),
  n_hotspot_fdr = sum(lisa_cluster == "High-high (hotspot)" &
                      p.adjust(lisa_p, "BH") < 0.05, na.rm = TRUE),
  n_lowlow    = sum(lisa_cluster == "Low-low"),
  n_islands   = sum(!has_nb)
)

# ---- 6. People in priority areas --------------------------------------------
people <- st_drop_geometry(idx) |>
  mutate(group = case_when(tier == "Robust priority" ~ "Robust priority",
                           !is.na(tier) ~ "Priority, sensitive to weights",
                           TRUE ~ "Other")) |>
  group_by(group) |>
  summarise(neighbourhoods = n(),
            population     = sum(pop_total, na.rm = TRUE),
            aged_65_plus   = sum(age_65plus, na.rm = TRUE),
            living_alone   = sum(hh_one_person, na.rm = TRUE),
            .groups = "drop")

# ---- 7. Green cover gap ------------------------------------------------------
# Urban neighbourhoods with vegetation data. The slope index of inequality
# (SII) is the modelled difference in vegetation cover between the most and
# least vulnerable ends of the population, from a population-weighted
# regression on each neighbourhood's ridit (its population-weighted rank).
urban_sf <- filter(idx, !is.na(fvc_pct))
urban <- urban_sf |>
  mutate(area_km2 = as.numeric(st_area(urban_sf)) / 1e6,
         log_density = log(pop_total / area_km2),
         svi10 = svi_score * 10) |>
  st_drop_geometry() |>
  arrange(svi_score) |>
  mutate(ridit = (cumsum(pop_total) - pop_total / 2) / sum(pop_total))

gap_stats <- function(d) {
  sii_fit <- lm(fvc_pct ~ ridit, data = d, weights = pop_total)
  b <- coef(sii_fit)
  c(sii      = unname(b["ridit"]),
    rii      = unname((b[1] + b[2]) / b[1]),
    crude    = unname(coef(lm(fvc_pct ~ svi10, data = d))["svi10"]),
    adjusted = unname(coef(lm(fvc_pct ~ svi10 + log_density, data = d))["svi10"]),
    within_chsa = unname(coef(lm(fvc_pct ~ svi10 + log_density + factor(chsa_code),
                                 data = d))["svi10"]))
}
gap_est <- gap_stats(urban)

# Bootstrap that resamples whole CHSAs, because neighbourhoods in the same
# area are not independent
chsa_ids <- unique(urban$chsa_code)
gap_boot <- t(replicate(1000, {
  pick <- sample(chsa_ids, replace = TRUE)
  d <- bind_rows(lapply(seq_along(pick), function(i)
         mutate(filter(urban, chsa_code == pick[i]), chsa_code = paste0(chsa_code, "_", i))))
  gap_stats(d)
}))
gap <- tibble(
  measure  = names(gap_est),
  estimate = gap_est,
  low      = apply(gap_boot, 2, quantile, 0.025, na.rm = TRUE),
  high     = apply(gap_boot, 2, quantile, 0.975, na.rm = TRUE)
)

indicator_rho <- tibble(
  indicator = ind_names,
  rho = sapply(ind_cols, function(v) cor(urban[[v]], urban$fvc_pct,
                                         method = "spearman", use = "complete.obs"))
)

# ---- Save --------------------------------------------------------------------
write_csv(
  tibble(DAUID = idx$DAUID, share_priority = share_priority, tier = tier,
         lisa_cluster = lisa_cluster, lisa_p = lisa_p),
  file.path(out_dir, "robustness_da.csv")
)
saveRDS(list(weights = weights_summary, leave_one_out = leave_one_out,
             missing = missing_summary, agreement = agreement,
             clustering = clustering, people = people, gap = gap,
             indicator_rho = indicator_rho, n_urban = nrow(urban),
             fvc_low_cut = fvc_low_cut),
        file.path(out_dir, "robustness_summary.rds"))

# ---- Checks (paste this output) ---------------------------------------------
str(weights_summary)
print(leave_one_out)
print(missing_scenarios)
str(agreement)
str(clustering)
print(people)
print(gap)
print(indicator_rho)
