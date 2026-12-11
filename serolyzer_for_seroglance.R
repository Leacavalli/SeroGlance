# =============================================================================
# serolyzer_for_seroglance.R
#
# Turns raw Luminex plate files into the SerolyzeR outputs that seroGlance
# (https://leacavalli.github.io/SeroGlance/) reads. It works for any number of
# plates and any antigen panel that SerolyzeR can read (xPONENT or INTELLIFLEX
# exports). For each plate, SerolyzeR fits a standard curve per antigen, then
# the script writes:
#
#   <OUTPUT_DIR>/merged_MFI.csv, merged_RAU.csv, merged_nMFI.csv
#       all plates in one table per value type: drop these in seroGlance
#   <OUTPUT_DIR>/per_plate/<plate>_MFI.csv, _RAU.csv, _nMFI.csv
#       one file per plate and value type (seroGlance reads these too)
#   <OUTPUT_DIR>/processing_log.csv
#       every SerolyzeR warning and error, by plate
#
# No cleaning is done: every acquired well and antigen is kept. If some samples,
# plates or antigens are of poor quality, remove them before using the outputs.
#
# Before running:
#   1. Install SerolyzeR once:  install.packages("SerolyzeR")
#   2. Put one data file per plate in INPUT_DIR. The plate name is the file name
#      without its extension (e.g. Plate01.csv -> Plate01).
#   3. SerolyzeR has to recognise the blank and standard wells. Either the plate
#      files already name them the way SerolyzeR expects (e.g. "BLANK" for
#      blanks, and "1/50", "S_1/50" or "Standard 1/50" for standards, the
#      dilution written as 1/x), or a layout file gives the well names:
#        - <plate>_layout.csv or <plate>_layout.xlsx next to each plate file, or
#        - one LAYOUT_FILE (below) used for every plate.
#      A layout file is an 8 x 12 grid (rows A-H, columns 1-12) of well names;
#      see SerolyzeR's documentation for the format.
#   4. Set the folders below and run the whole script.
# =============================================================================

library(SerolyzeR)


# ── Settings ─────────────────────────────────────────────────────────────────
INPUT_DIR    <- "raw_plates"        # folder with one data file per plate
OUTPUT_DIR   <- "serolyzer_output"  # created if it does not exist
FORMAT       <- "xPONENT"           # "xPONENT" or "INTELLIFLEX"
FILE_PATTERN <- "\\.csv$"           # which files in INPUT_DIR are plate files
LAYOUT_FILE  <- NULL                # one layout file for all plates, or NULL

NORMALISATION_TYPES   <- c("MFI", "RAU", "nMFI")
REFERENCE_DILUTION    <- "1/400"    # nMFI = MFI / MFI of this standard dilution
BLANK_ADJUSTMENT      <- FALSE      # TRUE raises MFI below the blank to the blank
                                    # (per-plate files only: SerolyzeR always
                                    # blank-adjusts the merged tables)
DETECT_HIGH_DOSE_HOOK <- TRUE       # SerolyzeR's check for a hook effect at the
                                    # most concentrated standards
MERGE_COLUMN_STRATEGY <- "union"    # "union" keeps every antigen (empty where a
                                    # plate lacks it); "intersection" keeps only
                                    # antigens found on every plate


# ── Plate files and their layouts ────────────────────────────────────────────
plate_files <- list.files(INPUT_DIR, pattern = FILE_PATTERN, full.names = TRUE,
                          ignore.case = TRUE)
plate_files <- plate_files[!grepl("_layout\\.(csv|xlsx?)$", plate_files, ignore.case = TRUE)]
if (length(plate_files) == 0)
  stop("No plate files matching '", FILE_PATTERN, "' in ", normalizePath(INPUT_DIR, mustWork = FALSE))

find_layout <- function(plate_file) {
  if (!is.null(LAYOUT_FILE)) return(LAYOUT_FILE)
  candidates <- paste0(tools::file_path_sans_ext(plate_file), "_layout.", c("csv", "xlsx", "xls"))
  candidates <- candidates[file.exists(candidates)]
  if (length(candidates) > 0) candidates[1] else NULL
}

dir_plates <- file.path(OUTPUT_DIR, "per_plate")
dir.create(dir_plates, recursive = TRUE, showWarnings = FALSE)
message(length(plate_files), " plate files in ", normalizePath(INPUT_DIR))


# ── Logging ──────────────────────────────────────────────────────────────────
# Warnings and errors are written to the log instead of stopping the run: a
# plate that cannot be read or processed is skipped and the others go on.
log_rows <- list()
add_log <- function(plate, step, level, msg) {
  log_rows[[length(log_rows) + 1]] <<- data.frame(
    plate = plate, step = step, level = level, message = gsub("\\s+", " ", msg))
}
run_logged <- function(expr, plate, step) {
  withCallingHandlers(
    tryCatch(expr, error = function(e) {
      add_log(plate, step, "error", conditionMessage(e))
      NULL
    }),
    warning = function(w) {
      # some xPONENT exports carry an "Avg Net MFI" block that SerolyzeR skips
      if (!grepl("Avg Net MFI", conditionMessage(w)))
        add_log(plate, step, "warning", conditionMessage(w))
      invokeRestart("muffleWarning")
    }
  )
}
# SerolyzeR prints some notes even with verbose = FALSE; this keeps the console tidy
quiet <- function(expr) {
  utils::capture.output(res <- suppressMessages(expr))
  res
}


# ── Read and process each plate ──────────────────────────────────────────────
plates <- list()
processed <- setNames(vector("list", length(NORMALISATION_TYPES)), NORMALISATION_TYPES)

for (i in seq_along(plate_files)) {
  f <- plate_files[i]
  p <- tools::file_path_sans_ext(basename(f))
  layout <- find_layout(f)
  message(sprintf("[%d/%d] %s%s", i, length(plate_files), p,
                  if (is.null(layout)) "" else paste0("  (layout: ", basename(layout), ")")))

  plate <- run_logged(quiet(read_luminex_data(f, layout, format = FORMAT, verbose = FALSE)),
                      p, "read")
  if (is.null(plate)) next
  plates[[p]] <- plate

  # writes per_plate/<plate>_<type>.csv: a sample_name column, then one column
  # per antigen, one row per well (blanks and standards included)
  for (type in NORMALISATION_TYPES) {
    out <- run_logged(quiet(process_plate(
      plate, normalisation_type = type, output_dir = dir_plates, write_output = TRUE,
      blank_adjustment = BLANK_ADJUSTMENT, reference_dilution = REFERENCE_DILUTION,
      detect_high_dose_hook = DETECT_HIGH_DOSE_HOOK, verbose = FALSE)),
      p, type)
    if (!is.null(out)) processed[[type]] <- c(processed[[type]], p)
  }
}


# ── Merged tables ────────────────────────────────────────────────────────────
# One table per value type: plate_name, sample_name, then one column per
# antigen. A plate SerolyzeR could not process for a type is left out of that
# table (see the log).
for (type in NORMALISATION_TYPES) {
  ok <- plates[names(plates) %in% processed[[type]]]
  left_out <- setdiff(names(plates), names(ok))
  if (length(left_out) > 0)
    add_log("all plates", paste("merged", type), "warning",
            paste("Left out of the merged table:", toString(left_out)))
  if (length(ok) == 0) next

  merged <- run_logged(quiet(suppressWarnings(   # already logged plate by plate
    merge_plate_outputs(ok, normalisation_type = type,
                        column_collision_strategy = MERGE_COLUMN_STRATEGY,
                        reference_dilution = REFERENCE_DILUTION,
                        detect_high_dose_hook = DETECT_HIGH_DOSE_HOOK,
                        verbose = FALSE))),
    "all plates", paste("merged", type))
  if (!is.null(merged))
    write.csv(merged, file.path(OUTPUT_DIR, paste0("merged_", type, ".csv")),
              row.names = FALSE, na = "")
}


# ── Log and summary ──────────────────────────────────────────────────────────
log_df <- if (length(log_rows) > 0) do.call(rbind, log_rows) else
  data.frame(plate = character(), step = character(), level = character(), message = character())
write.csv(log_df, file.path(OUTPUT_DIR, "processing_log.csv"), row.names = FALSE)

merged_files <- list.files(OUTPUT_DIR, pattern = "^merged_.*\\.csv$", full.names = TRUE)
message(sprintf("\nDone: %d of %d plates read; %d errors and %d warnings in processing_log.csv.",
                length(plates), length(plate_files),
                sum(log_df$level == "error"), sum(log_df$level == "warning")))
if (length(merged_files) > 0)
  message("Drop these files in seroGlance (https://leacavalli.github.io/SeroGlance/):\n  ",
          paste(normalizePath(merged_files), collapse = "\n  "))
if (any(log_df$level == "error")) print(log_df[log_df$level == "error", ], row.names = FALSE)
