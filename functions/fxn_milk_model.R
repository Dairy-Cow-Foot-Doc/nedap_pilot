# Milk after the first NEDLAME alert, by arm, adjusted for each cow's baseline.
#
# One row per cow-week (mean kg/day over the full weeks inside the window):
#   kg ~ arm + week + baseline * DIM group + lactation + breed
# with a random cow intercept and AR(1) correlation between a cow's weeks.
#
# - baseline is the cow's own mean over the milk_baseline_days before the alert,
#   entered as a covariate rather than used as a denominator. A % of baseline
#   lets the lowest producers dominate the mean.
# - DIM is at the ALERT (fixed at enrolment), in groups. It is there because
#   fresh cows are still climbing after the alert and later cows are declining;
#   the change is not a straight line in DIM. The baseline slope differs by DIM
#   group because a fresh cow's baseline is taken while she is still climbing, so
#   it predicts her later milk only about half as well.
# - Breed is Holstein (H, HO) against every other breed or cross. A cow with no
#   breed recorded stays in her own Unknown level, never in the other group.
# - No near-zero baseline filter: that exists in fxn_build_q1() only to protect a
#   % denominator, which this model does not have.
fxn_add_covariates <- function(cohort, animals) {
  breeds <- animals |> distinct(id_animal, breed)
  if (anyDuplicated(breeds$id_animal)) stop("an animal has more than one breed recorded")
  cohort |>
    select(-any_of("breed")) |>
    left_join(breeds, by = "id_animal") |>
    mutate(
      tx_group = factor(tx_group, c("Control", "TX (Trim)")),
      lact_grp = cut(lact_number, c(0, 1, 2, Inf), labels = c("1", "2", "3+")),
      dim_grp = cut(dim_at_nedlame, c(-1, 30, 60, Inf),
                    labels = c("0-30", "31-60", ">60")),
      breed_grp = factor(case_when(
        is.na(breed) | breed %in% c("", "-") ~ "Unknown",
        breed %in% c("H", "HO") ~ "Holstein",
        TRUE ~ "Other breed or cross"),
        c("Holstein", "Other breed or cross", "Unknown")))
}

fxn_build_milk_model <- function(cohort, milk_cohort, baseline, animals, params) {
  lb_per_kg <- 2.20462
  n_weeks <- params$milk_window_post %/% 7

  cows <- cohort |>
    select(id_animal, lact_number, tx_group, dim_at_nedlame, history_group) |>
    left_join(baseline, by = c("id_animal", "lact_number")) |>
    fxn_add_covariates(animals) |>
    mutate(base_kg = baseline_dmlk1 / lb_per_kg)

  weekly <- milk_cohort |>
    filter(day_rel >= 1, day_rel <= 7 * n_weeks, !is.na(dmlk1)) |>
    mutate(week = ceiling(day_rel / 7)) |>
    group_by(id_animal, lact_number, week) |>
    summarize(kg = mean(dmlk1) / lb_per_kg, .groups = "drop")

  d <- cows |>
    filter(!is.na(base_kg)) |>
    inner_join(weekly, by = c("id_animal", "lact_number")) |>
    mutate(wk = factor(week), breed_grp = fct_drop(breed_grp))
  if (anyNA(d |> select(tx_group, lact_grp, dim_grp, breed_grp)))
    stop("milk model: missing arm, lactation or DIM for a cow with milk")

  n_mm_no_base <- sum(is.na(cows$base_kg))
  list(milk_weekly = d,
       n_mm_weeks = n_weeks,
       n_mm_cows = n_distinct(d$id_animal),
       n_mm_no_base = n_mm_no_base,
       n_mm_no_post = nrow(cows) - n_mm_no_base - n_distinct(d$id_animal),
       n_mm_breed_unknown = n_distinct(d$id_animal[d$breed_grp == "Unknown"]),
       n_mm_last_week = n_distinct(d$id_animal[d$week == n_weeks]))
}

# Returns the adjusted weekly means per arm (averaged over the cows actually in
# the model) and the TX - Control gap overall and by week, with 95% CIs. No tests.
fxn_fit_milk_model <- function(d) {
  adj <- c("base_kg * dim_grp", "lact_grp", "breed_grp")
  fit <- function(arm_week) {
    f <- reformulate(c(arm_week, adj), "kg")
    do.call(nlme::lme, list(fixed = f, data = d, random = ~ 1 | id_animal,
                            correlation = nlme::corAR1(form = ~ week | id_animal),
                            control = nlme::lmeControl(opt = "optim")))
  }
  ci <- function(L, m) {
    est <- drop(L %*% nlme::fixef(m))
    se <- sqrt(rowSums((L %*% vcov(m)) * L))
    tibble(est = est, se = se, lo = est - 1.96 * se, hi = est + 1.96 * se)
  }
  # Mean design row for one arm-week, over every cow in the model
  cows <- d |> distinct(id_animal, .keep_all = TRUE)
  row_for <- function(m, arm, w) {
    nd <- cows
    nd$tx_group <- factor(arm, levels(d$tx_group))
    nd$wk <- factor(w, levels(d$wk))
    colMeans(model.matrix(delete.response(terms(m)), nd))
  }
  arms <- levels(d$tx_group)
  wks <- levels(d$wk)
  m_main <- fit(c("tx_group", "wk"))
  m_week <- fit("tx_group * wk")

  grid <- expand_grid(tx_group = arms, wk = wks)
  means_L <- t(mapply(\(a, w) row_for(m_week, a, w), grid$tx_group, grid$wk))
  gap_L <- t(sapply(wks, \(w) row_for(m_week, arms[2], w) - row_for(m_week, arms[1], w)))
  main_L <- matrix(row_for(m_main, arms[2], wks[1]) - row_for(m_main, arms[1], wks[1]), 1)

  list(mm_means = bind_cols(grid, ci(means_L, m_week)) |>
         mutate(tx_group = factor(tx_group, arms), week = as.numeric(wk)),
       mm_gap = bind_rows(
         bind_cols(tibble(period = "All weeks"), ci(main_L, m_main)),
         bind_cols(tibble(period = paste("Week", wks)), ci(gap_L, m_week))),
       mm_base_mean = mean(cows$base_kg))
}

# TX - Control milk gap within New and within Chronic cows, and the difference
# between those two gaps. Same model as above plus history and arm x history.
# Repeat cows stay in the model; there are too few to report.
fxn_fit_milk_history <- function(d) {
  d <- d |> mutate(history_group = fct_drop(factor(history_group)))
  if (anyNA(d$history_group)) stop("milk history model: a cow has no history group")
  m <- do.call(nlme::lme, list(
    fixed = kg ~ history_group + history_group:tx_group + wk + base_kg * dim_grp + lact_grp + breed_grp,
    data = d, random = ~ 1 | id_animal,
    correlation = nlme::corAR1(form = ~ week | id_animal),
    control = nlme::lmeControl(opt = "optim")))
  b <- nlme::fixef(m)
  V <- vcov(m)
  nm <- paste0("history_group", c("New", "Chronic"), ":tx_groupTX (Trim)")
  L <- matrix(0, 3, length(b), dimnames = list(NULL, names(b)))
  L[1, nm[1]] <- 1
  L[2, nm[2]] <- 1
  L[3, nm] <- c(1, -1)
  est <- drop(L %*% b)
  se <- sqrt(rowSums((L %*% V) * L))
  list(mm_history = tibble(group = c("New", "Chronic", "New minus Chronic"),
                           est = est, lo = est - 1.96 * se, hi = est + 1.96 * se))
}

fxn_plot_milk_model <- function(p, base_mean, cols) {
  labs_df <- p |> filter(week == max(week)) |>
    mutate(vj = if_else(est == max(est), -0.4, 1.4))
  dodge <- position_dodge(width = 0.15)
  ggplot(p, aes(week, est, colour = tx_group)) +
    geom_hline(yintercept = base_mean, linetype = "dashed", colour = "grey40") +
    geom_errorbar(aes(ymin = lo, ymax = hi), width = 0.12, position = dodge) +
    geom_line(linewidth = 1.05, position = dodge) +
    geom_point(size = 2.5, position = dodge) +
    geom_text(data = labs_df, aes(label = tx_group, vjust = vj), hjust = 0,
              nudge_x = 0.15, fontface = "bold", size = 4) +
    scale_colour_manual(values = cols) +
    scale_x_continuous(breaks = sort(unique(p$week)), expand = expansion(add = c(0.3, 0.9))) +
    theme_minimal() +
    theme(legend.position = "none", panel.grid.minor = element_blank()) +
    labs(x = "Week After First NEDLAME Alert", y = "Adjusted Milk (kg/day)",
         caption = "Points and bars: adjusted mean and 95% CI (mixed model). Dashed line: mean milk before the alert.")
}
