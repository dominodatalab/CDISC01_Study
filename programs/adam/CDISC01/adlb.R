# ==========================================================================
# Program : adlb.R
# Purpose : Derive ADLB (Laboratory Analysis Dataset, BDS) from SDTM LB
# Bundle  : ADLB Dataset (id 403fb30d-19c8-4d9e-baa2-bae2887bface)
# Study   : CDISC01 (project CDISC01_CSR)
# Inputs  : SDTM LB (CDISC01_SDTMBLIND, snapshot v57)
#           ADaM ADSL (CDISC01_CSR_DATA_DEV, snapshot v14)
# Output  : adlb.rds / adlb.xpt in ADAM_PATH
# Session : 20261213-234718-c94588~3164038a-6809-4f20-bb5f-0efba00494ab
# ==========================================================================
library(admiral)
library(dplyr)
library(lubridate)
library(stringr)
library(tibble)
library(haven)

lb <- haven::read_sas(file.path(Sys.getenv("SDTM_PATH"), "lb.sas7bdat")) |>
  convert_blanks_to_na()
adsl <- haven::read_sas(file.path(Sys.getenv("ADAM_INPUT_PATH"), "adsl.sas7bdat")) |>
  convert_blanks_to_na()

stopifnot(nrow(adsl) == n_distinct(adsl$USUBJID))
stopifnot(!anyDuplicated(lb[c("USUBJID", "LBSEQ")]))

# Starting data frame: all LB records (DOMAIN dropped, see admiral guidance)
adlb <- lb |>
  select(-DOMAIN)

# ---- Derive: TRTSDT · ADaMIG §3.2 ----
# REVIEW: ADSL snapshot v14 has no TRTSDT/TRTEDT/TRT01x variables. TRTSDT (needed for ADY and
#   baseline) is derived from ADSL.RFXSTDTC (date of first study treatment). Confirm against
#   the final ADSL, where TRTSDT should be taken directly.
adsl_trt <- adsl |>
  select(STUDYID, USUBJID, SUBJID, SITEID, RFXSTDTC) |>
  derive_vars_dt(
    new_vars_prefix = "TRTS",
    dtc = RFXSTDTC
  ) |>
  select(-RFXSTDTC)

adlb <- adlb |>
  derive_vars_merged(
    dataset_add = adsl_trt,
    new_vars = exprs(SUBJID, SITEID, TRTSDT),
    by_vars = exprs(STUDYID, USUBJID)
  )

# ---- Derive: PARAMCD, PARAM · ADaMIG §3.3.4.1 ----
# One parameter per lab test. PARAMCD = LBTESTCD (all <= 8 chars). PARAM = LBTEST with the
# standard unit in brackets. The unit is taken per test (not per record) so that PARAMCD and
# PARAM stay one-to-one even if a few records have a missing LBSTRESU.
# REVIEW: PARAMCD is LBTESTCD as the spec says, not the admiral template's renamed codes
#   (e.g. ALP, not ALKPH). Tests without a standard unit (urinalysis, morphology) get PARAM = LBTEST only.
param_lookup <- lb |>
  filter(!is.na(LBTESTCD)) |>
  group_by(LBTESTCD) |>
  summarise(
    LBTEST_P = first(LBTEST),
    UNIT_P = first(LBSTRESU[!is.na(LBSTRESU)]),
    .groups = "drop"
  ) |>
  mutate(
    PARAMCD = LBTESTCD,
    PARAM = if_else(is.na(UNIT_P), LBTEST_P, paste0(LBTEST_P, " (", UNIT_P, ")"))
  ) |>
  select(LBTESTCD, PARAMCD, PARAM)

stopifnot(
  all(nchar(param_lookup$PARAMCD) <= 8),
  !anyDuplicated(param_lookup$PARAMCD),
  !anyDuplicated(param_lookup$PARAM)
)

adlb <- adlb |>
  derive_vars_merged_lookup(
    dataset_add = param_lookup,
    new_vars = exprs(PARAMCD, PARAM),
    by_vars = exprs(LBTESTCD),
    print_not_mapped = FALSE
  )

# ---- Derive: PARCAT1 · ADaMIG §3.3.4.1 ----
# REVIEW: HBA1C (8 records) has no LBCAT in SDTM; PARCAT1 is left missing rather than invented.
#   Confirm whether it belongs under CHEMISTRY or OTHER.
adlb <- adlb |>
  mutate(PARCAT1 = LBCAT)

# REVIEW: PARCAT1N added per sponsor standard S-1, not in the spec. Order follows the spec
#   listing (CHEMISTRY / HEMATOLOGY / URINALYSIS / OTHER).
adlb <- adlb |>
  mutate(
    PARCAT1N = case_when(
      PARCAT1 == "CHEMISTRY" ~ 1L,
      PARCAT1 == "HEMATOLOGY" ~ 2L,
      PARCAT1 == "URINALYSIS" ~ 3L,
      PARCAT1 == "OTHER" ~ 4L,
      TRUE ~ NA_integer_
    )
  )

# PARAM to PARCAT1 must be many-to-one
stopifnot(nrow(distinct(filter(adlb, !is.na(PARCAT1)), PARAMCD, PARCAT1)) ==
            n_distinct(filter(adlb, !is.na(PARCAT1))$PARAMCD))

# ---- Derive: ADT, ADY · ADaMIG §3.3.3 ----
# Spec: partial dates are not imputed (date_imputation left NULL), so no ADTF is created.
adlb <- adlb |>
  derive_vars_dt(
    new_vars_prefix = "A",
    dtc = LBDTC
  ) |>
  derive_vars_dy(
    reference_date = TRTSDT,
    source_vars = exprs(ADT)
  )

# ---- Derive: AVISIT, AVISITN · ADaMIG §3.3.3 ----
# REVIEW: visit map is derived from the observed VISIT values (SCREENING 1, BASELINE, WEEK n).
#   Screening has no week, so AVISITN = -1 is a choice (spec gives only Baseline = 0); confirm.
#   Unscheduled, ambulatory ECG placement/removal and retrieval visits stay missing, per the spec.
adlb <- adlb |>
  mutate(
    AVISIT = case_when(
      str_detect(VISIT, "^SCREENING") ~ "Screening",
      VISIT == "BASELINE" ~ "Baseline",
      str_detect(VISIT, "^WEEK \\d+$") ~ str_to_title(VISIT),
      TRUE ~ NA_character_
    ),
    AVISITN = case_when(
      AVISIT == "Screening" ~ -1L,
      AVISIT == "Baseline" ~ 0L,
      !is.na(AVISIT) ~ as.integer(str_extract(VISIT, "\\d+"))
    )
  )

# AVISIT and AVISITN must be one-to-one
stopifnot(nrow(distinct(filter(adlb, !is.na(AVISIT)), AVISIT, AVISITN)) ==
            n_distinct(adlb$AVISIT, na.rm = TRUE))

# ---- Derive: AVAL, ANRLO, ANRHI · ADaMIG §3.3.4.1, §3.3.7 ----
# Straight copies from SDTM LB standard-unit variables; no unit conversion (sponsor standard S-9).
# Character-only results (urinalysis, morphology) have a missing AVAL; AVALC is not in the spec, so not derived.
adlb <- adlb |>
  mutate(
    AVAL = LBSTRESN,
    ANRLO = LBSTNRLO,
    ANRHI = LBSTNRHI
  )

# ---- Derive: ANRIND · ADaMIG §3.3.7 ----
# REVIEW: follows the spec literally: missing unless AVAL, ANRLO and ANRHI are all present.
#   admiral::derive_var_anrind() would also classify records with only one limit; not used here
#   because it would differ from the spec. Only LOW/NORMAL/HIGH are produced (no LOW LOW / HIGH HIGH).
adlb <- adlb |>
  mutate(
    ANRIND = case_when(
      is.na(AVAL) | is.na(ANRLO) | is.na(ANRHI) ~ NA_character_,
      AVAL < ANRLO ~ "LOW",
      AVAL > ANRHI ~ "HIGH",
      TRUE ~ "NORMAL"
    )
  )

# ---- Derive: ABLFL · ADaMIG §3.3.8 ----
# REVIEW: baseline = last non-missing AVAL on or before TRTSDT (spec), ties broken by VISITNUM, LBSEQ.
#   No BASETYPE is derived because the spec defines a single baseline per subject and PARAMCD.
#   Screen failures have no TRTSDT, so they get no baseline record.
adlb <- adlb |>
  restrict_derivation(
    derivation = derive_var_extreme_flag,
    args = params(
      by_vars = exprs(STUDYID, USUBJID, PARAMCD),
      order = exprs(ADT, VISITNUM, LBSEQ),
      new_var = ABLFL,
      mode = "last"
    ),
    filter = !is.na(AVAL) & !is.na(ADT) & !is.na(TRTSDT) & ADT <= TRTSDT
  )

# ---- Derive: BASE, BNRIND · ADaMIG §3.3.4.1, §3.3.7 ----
adlb <- adlb |>
  derive_var_base(
    by_vars = exprs(STUDYID, USUBJID, PARAMCD),
    source_var = AVAL,
    new_var = BASE
  ) |>
  derive_var_base(
    by_vars = exprs(STUDYID, USUBJID, PARAMCD),
    source_var = ANRIND,
    new_var = BNRIND
  )

# ---- Derive: CHG, PCHG · ADaMIG §3.3.4.1 ----
# REVIEW: "post-baseline" = ADT after TRTSDT (baseline is on or before TRTSDT per the ABLFL rule).
#   CHG/PCHG are left missing on baseline and pre-baseline records (producer choice, ADaMIG 3.3.4.1).
adlb <- adlb |>
  restrict_derivation(
    derivation = derive_var_chg,
    filter = !is.na(ADT) & !is.na(TRTSDT) & ADT > TRTSDT
  ) |>
  restrict_derivation(
    derivation = derive_var_pchg,
    filter = !is.na(ADT) & !is.na(TRTSDT) & ADT > TRTSDT
  ) |>
  # spec: PCHG missing if BASE is 0 (avoid Inf/NaN)
  mutate(PCHG = if_else(!is.na(BASE) & BASE == 0, NA_real_, PCHG))

# ---- Derive: ANL01FL · ADaMIG §3.3.8 ----
# REVIEW: ANL01FL definition is protocol/SAP-specific. Implemented from the spec as: among
#   post-baseline records (ADT > TRTSDT, same rule as CHG) with a non-missing AVAL and a mapped AVISIT,
#   flag one per subject, PARAMCD and AVISIT: the record with the smallest |ADY - VISITDY|
#   (LB.VISITDY = planned study day of the visit); ties go to the latest ADT, then the highest LBSEQ.
#   Records with no VISITDY or no AVISIT (unscheduled visits) are not flagged.
adlb <- adlb |>
  mutate(ANL_DIST = abs(ADY - VISITDY)) |>
  restrict_derivation(
    derivation = derive_var_extreme_flag,
    args = params(
      by_vars = exprs(STUDYID, USUBJID, PARAMCD, AVISIT),
      order = exprs(ANL_DIST, desc(ADT), desc(LBSEQ)),
      new_var = ANL01FL,
      mode = "first"
    ),
    filter = !is.na(AVAL) & !is.na(AVISIT) & !is.na(ANL_DIST) &
      !is.na(ADT) & !is.na(TRTSDT) & ADT > TRTSDT
  ) |>
  select(-ANL_DIST)

# ---- Finalize: labels, QC and outputs ----
labels <- c(
  STUDYID = "Study Identifier",
  USUBJID = "Unique Subject Identifier",
  SUBJID = "Subject Identifier for the Study",
  SITEID = "Study Site Identifier",
  TRTSDT = "Date of First Exposure to Treatment",
  TRTEDT = "Date of Last Exposure to Treatment",
  PARAMCD = "Parameter Code",
  PARAM = "Parameter",
  PARCAT1 = "Parameter Category 1",
  PARCAT1N = "Parameter Category 1 (N)",
  ADT = "Analysis Date",
  ADY = "Analysis Relative Day",
  AVISIT = "Analysis Visit",
  AVISITN = "Analysis Visit (N)",
  AVAL = "Analysis Value",
  ANRLO = "Analysis Normal Range Lower Limit",
  ANRHI = "Analysis Normal Range Upper Limit",
  ANRIND = "Analysis Reference Range Indicator",
  ABLFL = "Baseline Record Flag",
  BASE = "Baseline Value",
  CHG = "Change from Baseline",
  PCHG = "Percent Change from Baseline",
  BNRIND = "Baseline Reference Range Indicator",
  ANL01FL = "Analysis Record Flag 01"
)

# Column order (sponsor standard S-8): identifiers, then dates, then the rest
adlb <- adlb |>
  select(any_of(c("STUDYID", "USUBJID", "SUBJID", "SITEID", "TRTSDT", "TRTEDT")), everything())

for (v in intersect(names(labels), names(adlb))) attr(adlb[[v]], "label") <- labels[[v]]

# QC assertions
stopifnot(!anyDuplicated(adlb[c("USUBJID", "LBSEQ")]))
stopifnot(nrow(adlb) == nrow(lb))
if ("ABLFL" %in% names(adlb)) stopifnot(all(adlb$ABLFL %in% c("Y", NA)))
if ("ANL01FL" %in% names(adlb)) stopifnot(all(adlb$ANL01FL %in% c("Y", NA)))

out_dir <- Sys.getenv("ADAM_PATH")
saveRDS(adlb, file.path(out_dir, "adlb.rds"))
haven::write_xpt(adlb, file.path(out_dir, "adlb.xpt"), version = 5)
