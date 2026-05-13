args <- commandArgs(trailingOnly = TRUE)

parse_args <- function(values) {
  parsed <- list(
    input = "reports/collapse_watch_report.Rmd",
    state = "reports/state/report_state_plus_ai.json",
    output = "reports/output/global_macro_energy_systemic_risk_dossier.pdf"
  )
  i <- 1
  while (i <= length(values)) {
    key <- values[[i]]
    if (i == length(values)) stop(sprintf("Missing value for argument %s", key), call. = FALSE)
    value <- values[[i + 1]]
    if (key == "--input") parsed$input <- value
    if (key == "--state") parsed$state <- value
    if (key == "--output") parsed$output <- value
    i <- i + 2
  }
  parsed
}

ensure_package <- function(pkg) {
  if (!requireNamespace(pkg, quietly = TRUE)) {
    install.packages(pkg, repos = "https://cloud.r-project.org")
  }
}

required_packages <- c("rmarkdown", "jsonlite", "ggplot2", "dplyr", "tidyr", "knitr", "tibble", "readr", "scales")
invisible(lapply(required_packages, ensure_package))

tinytex_bin <- path.expand("~/Library/TinyTeX/bin/universal-darwin")
if (dir.exists(tinytex_bin)) Sys.setenv(PATH = paste(tinytex_bin, Sys.getenv("PATH"), sep = .Platform$path.sep))
if (requireNamespace("tinytex", quietly = TRUE)) {
  try(tinytex::tlmgr_repo("https://ctan.math.utah.edu/ctan/tex-archive/systems/texlive/tlnet"), silent = TRUE)
}

options <- parse_args(args)
output_dir <- dirname(options$output)
if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
Sys.setenv(CW_STATE_PATH = normalizePath(options$state, mustWork = TRUE))

rmarkdown::render(
  input = options$input,
  output_file = basename(options$output),
  output_dir = output_dir,
  envir = new.env(parent = globalenv())
)
