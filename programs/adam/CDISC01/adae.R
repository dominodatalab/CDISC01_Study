# ------------------------------------------------------------------------------
# Program : adae.R
# Purpose : Derive ADAE (Adverse Events Analysis Dataset, OCCDS) - first pass
# Bundle  : ADAE Dataset (id a474e5fc-a74e-4549-8f9d-fdad97700b43)
# Study   : CDISC01 (project CDISC01_CSR; STUDYID CDISCPILOT01)
# Inputs  : SDTM AE  - volume CDISC01_SDTMBLIND, snapshot v56 (SDTM_PATH)
#           ADaM ADSL - volume CDISC01_CSR_DATA_PROD, snapshot v5 (ADAM_INPUT_PATH)
# Spec    : adam_derivations_spec.csv (CDISC01_CSR_DATA_DEV, snapshot v4)
# Output  : adae.rds / adae.xpt in ADAM_PATH
# Session : 20261202-171933-2cac8d~3164038a-6809-4f20-bb5f-0efba00494ab
# ------------------------------------------------------------------------------
library(admiral)
library(dplyr)
library(lubridate)
library(haven)

# Read inputs (blanks -> NA, sponsor standard S-6)
ae <- haven::read_sas(file.path(Sys.getenv("SDTM_PATH"), "ae.sas7bdat")) |>
  convert_blanks_to_na() |>
  select(-DOMAIN)
adsl <- haven::read_sas(file.path(Sys.getenv("ADAM_INPUT_PATH"), "adsl.sas7bdat")) |>
  convert_blanks_to_na()

stopifnot(nrow(ae) > 0)

# One record per AE: AE is the starting data frame
adae <- ae

# ---- Derive: TRTSDT, TRTEDT · ADaMIG §3.2 ----
# REVIEW: the ADSL input (CDISC01_CSR_DATA_PROD v5) carries no TRTSDT/TRTEDT, only
#   RFXSTDTC/RFXENDTC. Treatment dates are derived here from those and merged onto ADAE.
#   Confirm with the ADSL programmer whether TRTSDT/TRTEDT should come from EX instead.
adsl_trt <- adsl |>
  derive_vars_dt(
    dtc = RFXSTDTC,
    new_vars_prefix = "TRTS",
    flag_imputation = "none"
  ) |>
  derive_vars_dt(
    dtc = RFXENDTC,
    new_vars_prefix = "TRTE",
    flag_imputation = "none"
  ) |>
  select(STUDYID, USUBJID, TRTSDT, TRTEDT)

stopifnot(nrow(adsl_trt) == n_distinct(adsl_trt$USUBJID))

adae <- adae |>
  derive_vars_merged(
    dataset_add = adsl_trt,
    by_vars = exprs(STUDYID, USUBJID)
  )

# ---- Derive: ASTDT · ADaMIG §3.3.3 ----
# ASTDT: analysis start date from AE.AESTDTC; partial starts imputed to first day (spec).
# highest_imputation = "M" is needed so year-only values (e.g. "2003") are imputed
# (admiral default "n" leaves them missing). ASTDTF is created by flag_imputation = "auto".
# REVIEW: year-only start dates (e.g. 2003, 2002, 2012-02) become 01JAN / 01FEB; they fall before
#   TRTSDT and so are not treatment emergent. Confirm this is the intended handling.
adae <- adae |>
  derive_vars_dt(
    dtc = AESTDTC,
    new_vars_prefix = "AST",
    highest_imputation = "M",
    date_imputation = "first",
    flag_imputation = "auto"
  )

# ---- Derive: AENDT · ADaMIG §3.3.3 ----
# AENDT: analysis end date from AE.AEENDTC; partial ends imputed to last day per spec.
# REVIEW: spec requires last-day imputation of AEENDTC, which conflicts with sponsor standard S-5
#   (do not impute partial end dates). Spec wins; AENDTF flags any imputed value. Ongoing AEs
#   (blank AEENDTC) stay missing and are not imputed.
adae <- adae |>
  derive_vars_dt(
    dtc = AEENDTC,
    new_vars_prefix = "AEN",
    highest_imputation = "M",
    date_imputation = "last",
    flag_imputation = "auto"
  )

# ---- Derive: ASTDY · ADaMIG §3.3.3 ----
# ASTDY: analysis start relative day, anchor TRTSDT (Day 1 = TRTSDT, no Day 0).
adae <- adae |>
  derive_vars_dy(
    reference_date = TRTSDT,
    source_vars = exprs(ASTDT)
  )

# ---- Derive: TRTEMFL · ADaMIG §3.1.5 ----
# TRTEMFL: "Y" if ASTDT >= TRTSDT and ASTDT <= TRTEDT + 30 days; otherwise NA (Y/null convention).
# REVIEW: 30-day window is taken from the spec. AEs with imputed start dates (ASTDTF populated)
#   are evaluated on the imputed date; a start imputed to the 1st of a month can fall before TRTSDT
#   and be excluded even if the true onset was after first dose. Confirm against the SAP.
adae <- adae |>
  derive_var_trtemfl(
    new_var = TRTEMFL,
    start_date = ASTDT,
    end_date = AENDT,
    trt_start_date = TRTSDT,
    trt_end_date = TRTEDT,
    end_window = 30
  )

# ---- Derive: ASEV, AREL ----
# ASEV / AREL: copied from AE.AESEV / AE.AEREL per spec (sponsor-defined variables).
# ASEVN / ARELN: numeric companions (sponsor standard S-1), ordered by increasing severity / relatedness.
# REVIEW: ASEVN and ARELN added per sponsor standard S-1, not in the spec. Orderings assumed:
#   MILD < MODERATE < SEVERE; NONE < REMOTE < POSSIBLE < PROBABLE. 4 AEs have blank AEREL -> AREL/ARELN = NA.
adae <- adae |>
  mutate(
    ASEV = AESEV,
    ASEVN = case_when(
      ASEV == "MILD" ~ 1L,
      ASEV == "MODERATE" ~ 2L,
      ASEV == "SEVERE" ~ 3L,
      TRUE ~ NA_integer_
    ),
    AREL = AEREL,
    ARELN = case_when(
      AREL == "NONE" ~ 1L,
      AREL == "REMOTE" ~ 2L,
      AREL == "POSSIBLE" ~ 3L,
      AREL == "PROBABLE" ~ 4L,
      TRUE ~ NA_integer_
    )
  )

# ---- Finalize: labels, QC and outputs ----
labels <- c(
  STUDYID = "Study Identifier",
  USUBJID = "Unique Subject Identifier",
  TRTSDT  = "Date of First Exposure to Treatment",
  TRTEDT  = "Date of Last Exposure to Treatment",
  TRTEMFL = "Treatment Emergent Analysis Flag",
  ASTDT   = "Analysis Start Date",
  ASTDTF  = "Analysis Start Date Imputation Flag",
  AENDT   = "Analysis End Date",
  AENDTF  = "Analysis End Date Imputation Flag",
  ASTDY   = "Analysis Start Relative Day",
  ASEV    = "Analysis Severity/Intensity",
  ASEVN   = "Analysis severity (N)",
  AREL    = "Analysis Causality",
  ARELN   = "Analysis causality (N)"
)
for (v in intersect(names(labels), names(adae))) attr(adae[[v]], "label") <- labels[[v]]

# Column order (sponsor standard S-8): keys, dates, then everything else
adae <- adae |>
  select(any_of(c("STUDYID", "USUBJID", "TRTSDT", "TRTEDT",
                  "ASTDT", "ASTDTF", "AENDT", "AENDTF", "ASTDY")),
         everything())

# QC assertions
stopifnot(nrow(adae) == nrow(ae))
stopifnot(all(adae$USUBJID %in% adsl$USUBJID))
stopifnot(nrow(distinct(adae, USUBJID, AESEQ)) == nrow(adae))
if ("TRTEMFL" %in% names(adae)) stopifnot(all(adae$TRTEMFL %in% c("Y", NA)))
if ("ASTDT" %in% names(adae)) stopifnot(!any(is.na(adae$ASTDT)))

out_dir <- Sys.getenv("ADAM_PATH")
saveRDS(adae, file.path(out_dir, "adae.rds"))
haven::write_xpt(adae, file.path(out_dir, "adae.xpt"), version = 5)
