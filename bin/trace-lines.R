# Runs a student's main.R, and sends each line it runs, the variables each line
# changes and what each line prints to the caller on the calls pipe in INTEROP_CALLS.
#
# R has no hook that runs on every line, so this file adds a call before each
# statement of the parsed program. Each added call carries its statement's source
# reference, so errors and the library's calls report the same lines as before.
# If main.R doesn't parse, or the rewrite fails, the program runs as written.

local({
  main <- "main.R"
  line_limit <- 10000
  value_limit <- 100

  # The quoted code in these calls is data, so nothing inside it is traced.
  untraced_calls <- c("quote", "bquote", "substitute", "expression", "alist", "~")

  # A parameter that the function hasn't read yet is read early only if its
  # argument's code uses these and nothing else, because running other code
  # early could call the world out of order.
  safe_calls <- c(
    "+", "-", "*", "/", "^", "%%", "%/%", ":", "(", "==", "!=", "<", ">", "<=", ">=", "!", "&", "|", "&&", "||", "c"
  )

  calls <- NULL
  frames <- list()
  sent <- 0
  stopped <- FALSE
  lazy_bindings <- NULL

  escape <- function(field) {
    if (!grepl("[\\\\\t\n\r]", field)) return(field)
    field <- gsub("\\", "\\\\", field, fixed = TRUE)
    field <- gsub("\t", "\\t", field, fixed = TRUE)
    field <- gsub("\n", "\\n", field, fixed = TRUE)
    gsub("\r", "\\r", field, fixed = TRUE)
  }

  write_events <- function(events) {
    if (!length(events)) return(invisible())
    if (is.null(calls)) calls <<- file(Sys.getenv("INTEROP_CALLS"), "w", raw = TRUE)
    writeLines(events, calls, useBytes = TRUE)
    flush(calls)
    invisible()
  }

  # R calls no function when output is written, so the program's output goes into
  # a raw connection, and each tracer call first sends what has built up there,
  # with the line that was running when it was printed. A print inside a
  # function gets the function's line, and `print(f())` gets its own line,
  # because f's frame has gone by the time the print runs.
  output <- NULL
  output_sink <- 0

  capture_output <- function() {
    output <<- rawConnection(raw(0), "w")
    sink(output)
    output_sink <<- sink.number()
  }

  output_line <- function() {
    if (stopped || !length(frames)) return("")
    line <- frames[[length(frames)]]$line
    if (is.na(line)) "" else line
  }

  # If the student's code has its own sink on top of this one, its output goes
  # where the student sent it, and this one waits until that sink is removed.
  send_output <- function() {
    if (is.null(output) || sink.number() != output_sink) return(invisible())
    bytes <- rawConnectionValue(output)
    if (!length(bytes)) return(invisible())
    sink()
    close(output)
    capture_output()
    text <- rawToChar(bytes[bytes != as.raw(0)])
    write_events(paste0("@stdout_written\t", output_line(), "\t", escape(text)))
  }

  release_output <- function() {
    send_output()
    if (!is.null(output) && sink.number() == output_sink) {
      sink()
      close(output)
    }
    output <<- NULL
  }

  describe <- function(value) {
    text <- if (is.atomic(value) && length(value) == 1 && is.null(attributes(value))) {
      if (is.character(value) && !is.na(value)) encodeString(value, quote = "\"") else as.character(value)
    } else {
      tryCatch(
        paste(deparse(value, width.cutoff = 500L, nlines = 2L, control = c("keepNA", "niceNames")), collapse = " "),
        error = function(error) "?"
      )
    }
    if (nchar(text) > value_limit) substr(text, 1, value_limit) else text
  }

  is_safe <- function(code, env) {
    if (is.name(code)) {
      name <- as.character(code)
      while (!identical(env, emptyenv())) {
        if (exists(name, envir = env, inherits = FALSE)) {
          return(!bindingIsActive(name, env) && !lazy_bindings(env, name))
        }
        env <- parent.env(env)
      }
      return(FALSE)
    }
    if (is.call(code)) {
      return(is.name(code[[1]]) && as.character(code[[1]]) %in% safe_calls &&
        all(vapply(as.list(code)[-1], is_safe, TRUE, env = env)))
    }
    is.atomic(code) && length(code) == 1
  }

  # A frame's variables. A function isn't a value the student set. A parameter
  # that hasn't been read yet is left out, unless its argument is safe to read,
  # because reading it runs its code. Only a frame's parameters can be unread,
  # so the frame lists the ones that might be in `unread`.
  variables <- function(frame, caller = NULL) {
    env <- frame$env
    names <- ls(env)
    if (!length(names)) return(list())
    if (length(frame$unread)) {
      lazy <- frame$unread[lazy_bindings(env, frame$unread)]
      frame$unread <- lazy
      for (name in lazy) {
        code <- eval(call("substitute", as.name(name)), env)
        if (is.null(caller) || !is_safe(code, caller)) names <- names[names != name]
      }
    }
    values <- mget(names, envir = env)
    values[!vapply(values, is.function, TRUE)]
  }

  # Each run of a function, and the program's top level, is a frame. A frame
  # remembers the line it is on and its variables as they were when it last
  # looked, so the next look can tell what that line changed.
  new_frame <- function(env, line) {
    frame <- new.env(parent = emptyenv())
    frame$env <- env
    frame$line <- line
    frame$values <- list()
    frame$unread <- if (identical(env, globalenv())) character() else ls(env)
    frame
  }

  frame_index <- function(env) {
    for (index in rev(seq_along(frames))) {
      if (identical(frames[[index]]$env, env)) return(index)
    }
    0
  }

  # The events for the variables the frame's line changed, except the ones in
  # `keep`, which stay to be sent with the next line.
  changes <- function(frame, now, keep = NULL) {
    events <- character()
    for (name in names(now)) {
      if (name %in% keep || identical(frame$values[[name]], now[[name]])) next
      events <- c(events, paste0("@variable_changed\t", frame$line, "\t", escape(name), "\t", escape(describe(now[[name]]))))
      frame$values[[name]] <- now[[name]]
    }
    events
  }

  # Each added call writes its events to the pipe at once, before the line's own calls to the world.
  line_started <- function(line, env, caller, keep = NULL) {
    send_output()
    if (stopped) return(invisible())
    index <- frame_index(env)
    entered <- index == 0
    if (entered) {
      # A function written on the line that calls it, such as one passed to
      # sapply(), runs as part of that line.
      frame <- new_frame(env, if (length(frames)) frames[[length(frames)]]$line else NA)
      frames[[length(frames) + 1]] <<- frame
      events <- character()
    } else {
      frame <- frames[[index]]
      events <- changes(frame, variables(frame), keep)
    }
    if (!identical(frame$line, line)) {
      sent <<- sent + 1
      if (sent > line_limit) {
        stopped <<- TRUE
        return(write_events(c(events, paste0("@lines_stopped\t", line))))
      }
      events <- c(events, paste0("@line_started\t", line))
    }
    frame$line <- line
    # A function's parameters are sent on its first line.
    if (entered) events <- c(events, changes(frame, variables(frame, caller)))
    write_events(events)
  }

  # The last line of a function has no line after it, so its changes are sent as the function returns.
  function_left <- function(env) {
    send_output()
    if (stopped) return(invisible())
    index <- frame_index(env)
    if (index == 0) return(invisible())
    frame <- frames[[index]]
    frames[[index]] <<- NULL
    write_events(changes(frame, variables(frame)))
  }

  trace_line <- function(line) line_started(line, parent.frame(), parent.frame(2))
  trace_loop <- function(line, variable) line_started(line, parent.frame(), parent.frame(2), keep = variable)
  trace_return <- function() function_left(parent.frame())

  # Each `else if` has no source reference of its own, so its line comes from
  # the parse data, in the order the rewrite meets them.
  else_if_lines <- function(parsed) {
    data <- utils::getParseData(parsed)
    data <- data[data$terminal & data$token != "COMMENT", ]
    data <- data[order(data$line1, data$col1), ]
    after_else <- which(data$token == "IF" & c(FALSE, head(data$token, -1) == "ELSE"))
    data[after_else, c("line1", "col1")]
  }

  rewrite <- function(parsed) {
    else_ifs <- else_if_lines(parsed)
    next_else_if <- 0
    srcfile <- attr(parsed, "srcfile")

    count_else_ifs <- function(code) {
      if (!is.call(code)) return(invisible())
      if (identical(code[[1]], as.name("if")) && length(code) == 4 && is.call(code[[4]]) &&
        identical(code[[4]][[1]], as.name("if"))) {
        next_else_if <<- next_else_if + 1
      }
      for (index in seq_along(code)) {
        part <- code[[index]]
        if (!missing(part)) count_else_ifs(part)
      }
    }

    trace_call <- function(fn, ...) as.call(c(list(fn), list(...)))

    # A block with a call before each statement. Each added call gets its
    # statement's source reference.
    block <- function(statements, srcrefs, first = NULL, first_srcref = NULL, whole = NULL, function_body = FALSE) {
      body <- list(as.name("{"))
      refs <- list(if (is.null(whole)) srcrefs[[1]] else whole)
      if (!is.null(first)) {
        body <- c(body, list(first))
        refs <- c(refs, list(first_srcref))
      }
      if (function_body) {
        body <- c(body, list(quote(on.exit(NULL, add = TRUE))))
        body[[length(body)]][[2]] <- trace_call(trace_return)
        refs <- c(refs, list(if (length(srcrefs)) srcrefs[[1]] else first_srcref))
      }
      for (index in seq_along(statements)) {
        srcref <- srcrefs[[index]]
        body <- c(body, list(trace_call(trace_line, srcref[1]), statement(statements[[index]], srcref)))
        refs <- c(refs, list(srcref, srcref))
      }
      code <- as.call(body)
      attr(code, "srcref") <- refs
      attr(code, "srcfile") <- srcfile
      code
    }

    # Rewrites a `{` that has its source references, or wraps one statement in a block.
    body_of <- function(code, srcref, first = NULL, function_body = FALSE) {
      if (is.call(code) && identical(code[[1]], as.name("{")) && !is.null(attr(code, "srcref"))) {
        refs <- attr(code, "srcref")
        return(block(as.list(code)[-1], refs[-1], first, refs[[1]], refs[[1]], function_body))
      }
      if (is.null(first) && !function_body) return(statement(code, srcref))
      block(list(code), list(srcref), first, srcref, srcref, function_body)
    }

    else_if_srcref <- function(srcref) {
      next_else_if <<- next_else_if + 1
      if (next_else_if > nrow(else_ifs)) stop("more else ifs than the parse data has")
      line <- else_ifs$line1[next_else_if]
      if (line < srcref[1] || line > srcref[3]) stop("an else if outside its statement")
      lloc <- as.integer(srcref)
      lloc[c(1, 7)] <- line
      lloc[c(2, 5)] <- else_ifs$col1[next_else_if]
      srcref(srcfile, lloc)
    }

    statement <- function(code, srcref) {
      if (!is.call(code)) return(code)
      head <- code[[1]]
      name <- if (is.name(head)) as.character(head) else ""

      if (name %in% untraced_calls) {
        count_else_ifs(code)
        return(code)
      }

      if (name == "function") {
        if (!is.null(code[[2]])) count_else_ifs(as.call(c(list(as.name("list")), as.list(code[[2]]))))
        code[[3]] <- body_of(code[[3]], srcref, function_body = TRUE)
        return(code)
      }

      if (name == "for") {
        loop <- trace_call(trace_loop, srcref[1], as.character(code[[2]]))
        code[[3]] <- statement(code[[3]], srcref)
        code[[4]] <- body_of(code[[4]], srcref, first = loop)
        return(code)
      }

      if (name == "while") {
        code[[2]] <- block(list(code[[2]]), list(srcref), whole = srcref)
        code[[3]] <- body_of(code[[3]], srcref)
        return(code)
      }

      if (name == "if") {
        code[[2]] <- statement(code[[2]], srcref)
        code[[3]] <- body_of(code[[3]], srcref)
        if (length(code) == 4) {
          other <- code[[4]]
          if (is.call(other) && identical(other[[1]], as.name("if"))) {
            inner <- else_if_srcref(srcref)
            code[[4]] <- block(list(other), list(inner), whole = inner)
          } else {
            code[[4]] <- body_of(other, srcref)
          }
        }
        return(code)
      }

      if (name == "{" && !is.null(attr(code, "srcref"))) {
        return(body_of(code, srcref))
      }

      for (index in seq_along(code)) {
        part <- code[[index]]
        if (missing(part) || is.null(part)) next
        code[[index]] <- statement(part, srcref)
      }
      code
    }

    srcrefs <- attr(parsed, "srcref")
    traced <- block(as.list(parsed), srcrefs, whole = srcrefs[[1]])
    if (next_else_if != nrow(else_ifs)) stop("fewer else ifs than the parse data has")
    exprs <- as.expression(as.list(traced)[-1])
    attr(exprs, "srcref") <- attr(traced, "srcref")[-1]
    attr(exprs, "srcfile") <- srcfile
    attr(exprs, "wholeSrcref") <- attr(parsed, "wholeSrcref")
    exprs
  }

  # rlang tells a parameter that hasn't been read from one that has, without
  # reading it. Loading rlang's namespace takes about 0.3 seconds, most of it in
  # its .onLoad, so this calls the routine behind rlang::env_binding_are_lazy()
  # straight from rlang's library, which loads in a few milliseconds. The
  # routine gives NULL when every binding is a plain value, and 3 for an
  # argument that hasn't been read. If the library has no such routine, the
  # tracer loads rlang's namespace.
  find_lazy_bindings <- function() {
    routine <- tryCatch(
      getNativeSymbolInfo("ffi_env_binding_types", library.dynam("rlang", "rlang", .libPaths())),
      error = function(error) NULL
    )
    if (!is.null(routine)) {
      return(function(env, names) {
        types <- .Call(routine, env, names)
        if (is.null(types)) logical(length(names)) else types == 3L
      })
    }
    if (requireNamespace("rlang", quietly = TRUE)) rlang::env_binding_are_lazy
  }

  if (Sys.getenv("INTEROP_CALLS") != "") lazy_bindings <- find_lazy_bindings()
  traced <- if (!is.null(lazy_bindings)) {
    # R compiles each function as it is first called. Compiling the tracer's
    # own functions took about 0.2 seconds of each run, and a long traced
    # program runs only about 4% slower uncompiled, so R compiles nothing while
    # the program is traced.
    jit <- compiler::enableJIT(0)
    rewritten <- tryCatch(rewrite(parse(main, keep.source = TRUE)), error = function(error) NULL)
    if (is.null(rewritten)) compiler::enableJIT(jit)
    rewritten
  }

  if (Sys.getenv("INTEROP_CALLS") != "") {
    capture_output()
    # The library calls this before it sends each call to the world, so text
    # printed earlier in the same statement arrives before the call.
    options(worlds.before_call = send_output)
    # The library stops the program with quit() when the world is done, and so
    # can the student. A finalizer still runs then.
    reg.finalizer(environment(), function(env) send_output(), onexit = TRUE)
  }
  # The handler sends the output before any handler around this file reports the error.
  withCallingHandlers(
    if (is.null(traced)) {
      source("main.R", keep.source = TRUE, print.eval = TRUE)
    } else {
      source(exprs = traced, print.eval = TRUE)
      function_left(globalenv())
    },
    error = function(error) send_output()
  )
  release_output()
})
