# ==============================================================================
# Program : adae.R
# Purpose : Derive ADAE (Adverse Events Analysis Dataset, OCCDS) - first pass
# Bundle  : ADAE Dataset (id a474e5fc-a74e-4549-8f9d-fdad97700b43)
# Study   : CDISC01 (project CDISC01_CSR)
# Inputs  : SDTM AE  - volume CDISC01_SDTMBLIND, snapshot v56 (SDTM_PATH)
#           ADaM ADSL - volume CDISC01_CSR_DATA_PROD, snapshot v5 (ADAM_INPUT_PATH)
# Output  : adae.rds / adae.xpt in ADAM_PATH
# Session : 20261207-172404-502910~3164038a-6809-4f20-bb5f-0efba00494ab
# ==============================================================================

library(admiral)
library(dplyr)
library(lubridate)
library(haven)
fjef
# ---- Read inputs --------------------------------------------------------------
ae <- haven::read_sas(file.path(Sys.getenv("SDTM_PATH"), "ae.sas7bdat")) |>
  convert_blanks_to_na()
adsl <- haven::read_sas(file.path(Sys.getenv("ADAM_INPUT_PATH"), "adsl.sas7bdat")) |>
  convert_blanks_to_na()

stopifnot(nrow(ae) > 0)
stopifnot(nrow(adsl) == dplyr::n_distinct(adsl$USUBJID))

# ---- Starting data frame: one record per AE (AE is the spine) -----------------
adae <- ae |>
  select(-DOMAIN)

# ---- Derive: TRTSDT, TRTEDT · ADaMIG §3.2 ----
# TRTSDT/TRTEDT: the ADSL input has no TRTSDT/TRTEDT, so derive them from
# ADSL.RFXSTDTC / RFXENDTC (first / last study treatment date) and merge onto AE.
# REVIEW: ADSL input lacks TRTSDT/TRTEDT. Using RFXSTDTC/RFXENDTC as proxy; confirm
#   against the production ADSL definition (EX-based) before final use.
# No imputation (sponsor standard S-5: do not impute partial end dates); a missing
#   RFXENDTC leaves TRTEDT missing.
adsl_trt <- adsl |>
  select(STUDYID, USUBJID, RFXSTDTC, RFXENDTC) |>
  derive_vars_dt(dtc = RFXSTDTC, new_vars_prefix = "TRTS") |>
  derive_vars_dt(dtc = RFXENDTC, new_vars_prefix = "TRTE") |>
  select(STUDYID, USUBJID, TRTSDT, TRTEDT)
adae <- adae |>
  derive_vars_merged(
    dataset_add = adsl_trt,
    by_vars     = exprs(STUDYID, USUBJID)
  )

# ---- Derive: ASTDT, AENDT · ADaMIG §3.3.3 ----
# ASTDT/ASTDTF from AE.AESTDTC (first-day imputation); AENDT/AENDTF from AE.AEENDTC
# (last-day imputation). Imputation flags are kept (sponsor standard S-5).
# REVIEW: sponsor standard S-5 says not to impute partial end dates, but the spec
#   asks for last-day imputation of AEENDTC. Spec wins; AENDTF records any imputation.
#   Ongoing AEs (missing AEENDTC, 473 records) stay missing.
adae <- adae |>
  derive_vars_dt(
    dtc             = AESTDTC,
    new_vars_prefix = "AST",
    date_imputation = "first",
    flag_imputation = "auto"
  ) |>
  derive_vars_dt(
    dtc             = AEENDTC,
    new_vars_prefix = "AEN",
    date_imputation = "last",
    flag_imputation = "auto"
  )

# ---- Derive: ASTDY · ADaMIG §3.3.3 ----
# ASTDY: study day of ASTDT relative to TRTSDT (Day 1 = TRTSDT, no Day 0).
adae <- adae |>
  derive_vars_dy(
    reference_date = TRTSDT,
    source_vars    = exprs(ASTDT)
  )

# ---- Derive: TRTEMFL · ADaMIG §3.1.5 ----
# TRTEMFL: "Y" if ASTDT >= TRTSDT and ASTDT <= TRTEDT + 30 days, else NA (Y/null, ADaMIG 3.1.4).
# REVIEW: 30-day post-treatment window is taken from the spec; confirm against the SAP.
# REVIEW: admiral treats a missing TRTEDT as ongoing treatment (no upper bound) and a
#   missing ASTDT as treatment-emergent; subjects without TRTSDT (e.g. screen failures) get NA.
adae <- adae |>
  derive_var_trtemfl(
    new_var                 = TRTEMFL,
    start_date              = ASTDT,
    end_date                = AENDT,
    trt_start_date          = TRTSDT,
    trt_end_date            = TRTEDT,
    end_window              = 30,
    ignore_time_for_trt_end = TRUE
  )

# ---- Derive: ASEV, AREL ----
# ASEV/AREL: copied from AE.AESEV / AE.AEREL per spec (values already in SDTM CT:
#   MILD/MODERATE/SEVERE; NONE/REMOTE/POSSIBLE/PROBABLE; 4 AEREL records are missing and stay NA).
# REVIEW: ASEVN added per sponsor standard S-1, not in the spec (ordered category).
# REVIEW: ARELN added per sponsor standard S-1, not in the spec. Ordering
#   NONE < REMOTE < POSSIBLE < PROBABLE is assumed; confirm with the SAP.
adae <- adae |>
  mutate(
    ASEV  = AESEV,
    ASEVN = case_when(
      ASEV == "MILD"     ~ 1L,
      ASEV == "MODERATE" ~ 2L,
      ASEV == "SEVERE"   ~ 3L
    ),
    AREL  = AEREL,
    ARELN = case_when(
      AREL == "NONE"     ~ 1L,
      AREL == "REMOTE"   ~ 2L,
      AREL == "POSSIBLE" ~ 3L,
      AREL == "PROBABLE" ~ 4L
    )
  )

# ---- Finalize: labels, QC and outputs ----
# ---- Finalize -----------------------------------------------------------------
labels <- c(
  STUDYID = "Study Identifier",
  USUBJID = "Unique Subject Identifier",
  SUBJID  = "Subject Identifier for the Study",
  SITEID  = "Study Site Identifier",
  TRTSDT  = "Date of first exposure to treatment",
  TRTEDT  = "Date of last exposure to treatment",
  ASTDT   = "Analysis Start Date",
  ASTDTF  = "Analysis Start Date Imputation Flag",
  AENDT   = "Analysis End Date",
  AENDTF  = "Analysis End Date Imputation Flag",
  ASTDY   = "Analysis Start Relative Day",
  TRTEMFL = "Treatment Emergent Analysis Flag",
  ASEV    = "Analysis Severity/Intensity",
  ASEVN   = "Analysis severity (N)",
  AREL    = "Analysis Causality",
  ARELN   = "Analysis causality (N)"
)
for (v in intersect(names(labels), names(adae))) attr(adae[[v]], "label") <- labels[[v]]

# Column order (sponsor standard S-8): identifiers, dates, then everything else
adae <- adae |>
  select(
    any_of(c("STUDYID", "USUBJID", "SUBJID", "SITEID",
             "TRTSDT", "TRTEDT", "ASTDT", "ASTDTF", "AENDT", "AENDTF", "ASTDY")),
    everything()
  )

# ---- QC assertions ------------------------------------------------------------
stopifnot(nrow(adae) == nrow(ae))
stopifnot(!anyDuplicated(adae[c("USUBJID", "AESEQ")]))
if ("TRTEMFL" %in% names(adae)) stopifnot(all(adae$TRTEMFL %in% c("Y", NA)))

# ---- Write outputs ------------------------------------------------------------
out_dir <- Sys.getenv("ADAM_PATH")
saveRDS(adae, file.path(out_dir, "adae.rds"))
haven::write_xpt(adae, file.path(out_dir, "adae.xpt"), version = 5)
