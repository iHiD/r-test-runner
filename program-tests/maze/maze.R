source("interop.R")

move <- function() {
  invisible(exec_interop("move"))
}

turn_left <- function() {
  invisible(exec_interop("turn_left"))
}

turn_right <- function() {
  invisible(exec_interop("turn_right"))
}

can_move <- function() {
  exec_interop("can_move") == "true"
}
