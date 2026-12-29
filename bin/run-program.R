# Runs a student's main.R, and sends its error to the caller as data if it fails.
# The caller's calls pipe is in INTEROP_CALLS. R still prints the error to the
# error output and stops the program with exit code 1, as it does without this file.

local({
  main <- "main.R"

  escape <- function(field) {
    field <- if (length(field) == 0 || is.na(field[1])) "" else as.character(field[1])
    field <- gsub("\\", "\\\\", field, fixed = TRUE)
    field <- gsub("\t", "\\t", field, fixed = TRUE)
    field <- gsub("\n", "\\n", field, fixed = TRUE)
    gsub("\r", "\\r", field, fixed = TRUE)
  }

  send <- function(name, ...) {
    calls <- Sys.getenv("INTEROP_CALLS")
    if (calls == "") {
      return(invisible())
    }
    pipe <- file(calls, "w", raw = TRUE)
    writeLines(paste(c(paste0("@", name), vapply(list(...), escape, "")), collapse = "\t"), pipe)
    close(pipe)
  }

  in_main <- function(srcref) {
    !is.null(srcref) && identical(basename(attr(srcref, "srcfile")$filename), main)
  }

  # R prints a parse error as "main.R:4:15: unexpected '{'", then the lines around it.
  report_syntax_error <- function(error) {
    message <- conditionMessage(error)
    place <- regmatches(message, regexec("^main\\.R:(\\d+):(\\d+): ([^\n]*)", message))[[1]]
    if (length(place) == 0) {
      place <- c("", "", "", message)
    }
    send(
      "error_raised", "syntax", place[2], class(error)[1], place[4],
      "file", main, "start_column", place[3], "raw", paste0("Error: ", message)
    )
  }

  # Each call that R is running carries the place it was made from. A place in
  # main.R is inside the function that the call before it called, or at the top
  # level when it is the first place in main.R.
  stack <- function(calls, functions) {
    frames <- list()
    for (index in seq_along(calls)) {
      srcref <- attr(calls[[index]], "srcref")
      if (!in_main(srcref)) next
      caller <- if (index > 1) functions[[index - 1]] else NULL
      if (is.function(caller) && in_main(attr(caller, "srcref"))) {
        name <- paste(deparse(calls[[index - 1]][[1]]), collapse = "")
      } else if (length(frames) == 0) {
        name <- ""
      } else {
        next
      }
      frame <- list(line = srcref[1], name = name)
      if (!length(frames) || !identical(frames[[1]], frame)) frames <- c(list(frame), frames)
    }
    frames
  }

  report_runtime_error <- function(error, calls, functions) {
    frames <- stack(calls, functions)
    call <- conditionCall(error)
    raw <- if (is.null(call)) {
      paste0("Error: ", conditionMessage(error))
    } else {
      paste0("Error in ", paste(deparse(call), collapse = "\n"), " : ", conditionMessage(error))
    }
    line <- if (length(frames)) frames[[1]]$line else ""
    send("error_raised", "runtime", line, class(error)[1], conditionMessage(error), "file", main, "raw", raw)
    for (frame in frames) send("error_frame_added", frame$line, main, frame$name)
  }

  parsed <- tryCatch(parse(main, keep.source = TRUE), error = function(error) error)
  if (inherits(parsed, "error")) {
    report_syntax_error(parsed)
  }

  withCallingHandlers(
    source(file.path(commandArgs(trailingOnly = TRUE)[1], "trace-lines.R")),
    error = function(error) {
      if (inherits(parsed, "error")) return()
      count <- sys.nframe()
      report_runtime_error(error, sys.calls(), lapply(seq_len(count), sys.function))
    }
  )
})
