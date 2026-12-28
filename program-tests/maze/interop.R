exec_interop <- local({
  calls <- file(Sys.getenv("INTEROP_CALLS"), "w", raw = TRUE)
  replies <- file(Sys.getenv("INTEROP_REPLIES"), "r", raw = TRUE)
  call_tokens <- NULL

  # A call's source reference covers the whole statement it is part of, so the
  # condition of an `else if` would be reported on the line of the first `if`.
  # If the statement names the function once, that is the line.
  line_in_statement <- function(call, srcref) {
    if (srcref[1] == srcref[3] || !is.name(call[[1]])) {
      return(srcref[1])
    }
    if (is.null(call_tokens)) {
      tokens <- utils::getParseData(attr(srcref, "srcfile"))
      call_tokens <<- tokens[tokens$token == "SYMBOL_FUNCTION_CALL", c("line1", "text")]
    }
    lines <- call_tokens$line1[
      call_tokens$text == as.character(call[[1]]) &
        call_tokens$line1 >= srcref[1] & call_tokens$line1 <= srcref[3]
    ]
    if (length(lines) == 1) lines else srcref[1]
  }

  caller_line <- function() {
    for (call in rev(sys.calls())) {
      srcref <- attr(call, "srcref")
      if (!is.null(srcref) && basename(attr(srcref, "srcfile")$filename) == "main.R") {
        return(line_in_statement(call, srcref))
      }
    }
    0
  }

  field <- function(value) {
    if (is.logical(value)) tolower(value) else format(value, scientific = FALSE, digits = 15, trim = TRUE)
  }

  function(name, ...) {
    fields <- c(name, caller_line(), vapply(list(...), field, ""))
    # A runner that holds back the program's output sends it here, before the call.
    getOption("worlds.before_call", function() NULL)()
    writeLines(paste(fields, collapse = "\t"), calls)
    flush(calls)

    reply <- readLines(replies, n = 1)
    status <- sub("\t.*", "", reply)
    if (identical(status, "done")) {
      quit(save = "no", status = 0, runLast = FALSE)
    }
    if (!identical(status, "ok")) {
      quit(save = "no", status = 1, runLast = FALSE)
    }
    sub("^[^\t]*\t?", "", reply)
  }
})

exec_interop("program_started")
