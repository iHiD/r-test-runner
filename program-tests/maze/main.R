source("maze.R")

move()
if (can_move()) {
  turn_left()
} else {
  turn_right()
}

cat("finished\n")
quit(status = 3)
