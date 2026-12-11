# SkyView locomotion score around the first NEDLAME alert, by arm.
# Used by report_nedlame_treatment_comparison_fx.qmd (plan Round 40).
#
# Source: data/Cow_Scores - SkyView export, every scored cow, 2026-05-01 to
# 2026-10-31, one row per reading. Higher score = sounder (HEALTHY ~70, LAME ~40).

fxn_read_skyview_scores <- function(dir = "data/Cow_Scores") {
  files <- list.files(dir, pattern = "locomotion_scores.*\\.csv$",
                      recursive = TRUE, full.names = TRUE)
  stopifnot(length(files) > 0)
  readings <- purrr::map_dfr(files, \(f) readr::read_csv(
    f, col_select = c(animalUuid, animalNumber, timestampUtc, timestampLocal, locomotionScore),
    col_types = readr::cols(.default = "c"), progress = FALSE))
  readings |>
    distinct(animalUuid, timestampUtc, .keep_all = TRUE) |>
    transmute(id = animalNumber, animalUuid,
              # timestampLocal carries a misleading "Z"; it is US/Central wall time
              date = as.Date(substr(timestampLocal, 1, 10)),
              score = as.numeric(locomotionScore)) |>
    filter(!is.na(score))
}

# One row per cow-day (daily mean score), days -pre..post from the first alert,
# plus what her first trim after the alert found.
fxn_build_score_trend <- function(cohort, lame_data, events_formatted, scores,
                                  day_min = -14, day_max = 90, trim_window = 30) {
  coh <- cohort |>
    mutate(id = as.character(id)) |>
    select(id_animal, id, lact_number, tx_group, first_nedlame_date, date_left, date_obs_end)

  # Animal numbers are reused. SkyView keeps scoring a number after its cow is
  # sold, so the readings go to whoever wears it next. Keep only the SkyView
  # animal(s) scored within 7 days of the cow's alert; if two are, she cannot
  # be told apart and is left out. Then drop every reading after date_left.
  uuid_keep <- scores |>
    inner_join(coh |> select(id, first_nedlame_date), by = "id") |>
    filter(abs(as.numeric(date - first_nedlame_date)) <= 7) |>
    distinct(id, animalUuid)
  ambiguous_ids <- uuid_keep |> count(id) |> filter(n > 1) |> pull(id)
  uuid_keep <- uuid_keep |> filter(!id %in% ambiguous_ids)

  daily <- scores |>
    semi_join(uuid_keep, by = c("id", "animalUuid")) |>
    group_by(id, date) |>
    summarize(score = mean(score), .groups = "drop")

  d_all <- coh |>
    inner_join(daily, by = "id", relationship = "one-to-many") |>
    mutate(day = as.numeric(date - first_nedlame_date)) |>
    filter(between(day, day_min, day_max))
  after_left <- d_all |> filter(!is.na(date_left), date > date_left)
  d <- d_all |> filter(is.na(date_left) | date <= date_left)

  # What the first trim visit on or after the alert found. Lesion coding is
  # lame_data's (local fxn_code_lesions override); a visit with no lame_data
  # row is "lesion unknown" and halts below rather than being guessed.
  visits <- events_formatted |>
    filter(event %in% c("LAME", "FOOTRIM", "TRIM")) |>
    distinct(id_animal, lact_number, date_event)
  lesion_day <- lame_data |>
    group_by(id_animal, lact_number, date_event) |>
    summarize(lesion = max(lesion, na.rm = TRUE), .groups = "drop") |>
    mutate(lesion = if_else(is.finite(lesion), lesion, NA_real_))
  first_trim <- visits |>
    inner_join(coh |> select(id_animal, lact_number, first_nedlame_date, date_obs_end),
               by = c("id_animal", "lact_number")) |>
    filter(date_event >= first_nedlame_date, date_event <= date_obs_end) |>
    group_by(id_animal, lact_number) |>
    slice_min(date_event, n = 1, with_ties = FALSE) |>
    ungroup() |>
    left_join(lesion_day, by = c("id_animal", "lact_number", "date_event")) |>
    transmute(id_animal, days_to_trim = as.numeric(date_event - first_nedlame_date), lesion)

  found_levels <- c("Lesion at trim", "No lesion at trim",
                    paste0("Not trimmed within ", trim_window, " d"))
  trim_found <- coh |>
    select(id_animal, id, tx_group) |>
    left_join(first_trim, by = "id_animal") |>
    mutate(found = case_when(
      is.na(days_to_trim) | days_to_trim > trim_window ~ found_levels[3],
      lesion == 1 ~ found_levels[1],
      lesion == 0 ~ found_levels[2]))
  if (anyNA(trim_found$found))
    stop(sum(is.na(trim_found$found)), " cows have a trim visit with no lesion coding.")
  trim_found <- trim_found |> mutate(found = factor(found, found_levels))

  d <- d |>
    left_join(trim_found |> select(id, found), by = "id") |>
    mutate(tx_group = factor(tx_group, c("Control", "TX (Trim)")),
           grp6 = interaction(tx_group, found, sep = " | "))

  list(score_daily = d, score_trim_found = trim_found,
       score_ambiguous_ids = ambiguous_ids,
       n_score_after_left_days = nrow(after_left),
       n_score_after_left_cows = n_distinct(after_left$id),
       n_score_cows = n_distinct(d$id),
       n_score_no_data = nrow(coh) - n_distinct(d$id))
}

# Linear mixed model, one row per cow-day:
#   score ~ group * ns(day, knots) + (1 + ns(day, 3) | cow)
# Knots are tight around day 0 because the score falls ~15 points in the five
# days before the alert. Each cow gets her own level and curve shape, so the CI
# allows for the same cows being scored every day. Day-to-day autocorrelation
# beyond that is not modelled, so the bands may be slightly narrow. Population
# curves and 95% CIs come from the fixed effects. No tests are reported.
fxn_fit_score_trend <- function(d, day_min = -14, day_max = 90,
                                knots = c(-5, -2, 0, 3, 7, 14, 21, 30, 45, 60)) {
  rb <- splines::ns(d$day, df = 3)
  d <- d |> mutate(r1 = rb[, 1], r2 = rb[, 2], r3 = rb[, 3])
  bk <- c(day_min, day_max)
  ctrl <- lme4::lmerControl(optimizer = "bobyqa", calc.derivs = FALSE)
  fit <- function(g) {
    f <- as.formula(paste0("score ~ ", g, " * splines::ns(day, knots = knots, Boundary.knots = bk)",
                           " + (1 + r1 + r2 + r3 | id)"))
    m <- lme4::lmer(f, data = d, REML = TRUE, control = ctrl)
    if (lme4::isSingular(m) || length(m@optinfo$conv$lme4$messages))
      stop("score model (", g, ") did not converge cleanly")
    m
  }
  pred <- function(m, newdata) {
    tt <- delete.response(terms(m, fixed.only = TRUE))
    xl <- m@frame |> select(any_of(c("tx_group", "grp6"))) |> purrr::map(levels)
    X  <- model.matrix(tt, model.frame(tt, newdata, xlev = xl))
    fit <- drop(X %*% lme4::fixef(m))
    se  <- sqrt(rowSums((X %*% as.matrix(vcov(m))) * X))
    newdata |> mutate(fit = fit, lo = fit - 1.96 * se, hi = fit + 1.96 * se)
  }
  m_arm <- fit("tx_group")
  m_grp <- fit("grp6")
  days <- day_min:day_max
  p_arm <- pred(m_arm, tidyr::expand_grid(tx_group = levels(d$tx_group), day = days))
  p_grp <- pred(m_grp, tidyr::expand_grid(grp6 = levels(d$grp6), day = days)) |>
    tidyr::separate(grp6, c("tx_group", "found"), sep = " \\| ", remove = FALSE) |>
    mutate(found = factor(found, levels(d$found)))
  n_found <- d |> group_by(tx_group, found) |>
    summarize(cows = n_distinct(id), cows_d30 = n_distinct(id[day == 30]), .groups = "drop")
  list(score_p_arm = p_arm, score_p_grp = p_grp, score_n_found = n_found,
       score_resid_sd = sigma(m_arm))
}

# Figures: fitted mean + 95% CI, raw daily means as dots, lines labelled
# directly in their own colour (higher line above, lower below) at label_day.
fxn_plot_score_trend <- function(p, d, facet = FALSE, label_day = 14, cols) {
  keys <- c("tx_group", if (facet) "found")
  raw <- d |> group_by(across(all_of(c(keys, "day")))) |>
    summarize(mean = mean(score), .groups = "drop")
  labs_df <- p |> filter(day == label_day) |>
    group_by(across(any_of("found"))) |>
    mutate(vj = if_else(fit == max(fit), -1.6, 2.4)) |>
    ungroup()
  if (facet) labs_df <- labs_df |> filter(found == levels(p$found)[1])
  g <- ggplot(p, aes(day, fit, colour = tx_group, fill = tx_group)) +
    geom_vline(xintercept = 0, linetype = "dashed", colour = "grey40") +
    geom_point(data = raw, aes(y = mean), size = 0.5, alpha = 0.3) +
    geom_ribbon(aes(ymin = lo, ymax = hi), alpha = 0.2, colour = NA) +
    geom_line(linewidth = 1.05) +
    geom_text(data = labs_df, aes(label = tx_group, vjust = vj), fontface = "bold", size = 4) +
    scale_colour_manual(values = cols) + scale_fill_manual(values = cols) +
    scale_x_continuous(breaks = c(-14, -7, 0, 15, 30, 45, 60, 75, 90)) +
    theme_minimal() +
    theme(legend.position = "none", panel.grid.minor = element_blank()) +
    labs(x = "Days Relative to First NEDLAME Alert", y = "SkyView Locomotion Score",
         caption = "Line and band: fitted mean and 95% CI (mixed model). Dots: raw daily means. Higher score = sounder.")
  if (facet) g <- g + facet_wrap(~found, nrow = 1) +
    theme(strip.text = element_text(face = "bold", size = 11))
  g
}
