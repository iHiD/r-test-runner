#!/usr/bin/env bash

# Synopsis:
# Test bin/run-program.sh by running the program in program-tests/maze with a
# stand-in for the caller on the other end of the two named pipes.

# Output:
# One line per test, and the differences for each test that fails.

# Example:
# ./bin/run-program-tests.sh

set -uo pipefail

program_dir="$(realpath program-tests/maze)"
# bin/run-program.sh sends this line before the program starts.
launched=$'@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.stdout_per_line\tprograms.executed_lines\tprograms.structured_errors\n'
exit_code=0

# Runs the program, answers each call with the next argument (or "ok" once
# they run out), and compares the calls, the output and the exit code.
# The lines and variables the program sends are left out of the calls, unless
# trace is set. Its output arrives on the calls pipe as @stdout_written. If main is set, it replaces the program's main.R.
function check {
  local name="${1}" expected_calls="${2}" expected_output="${3}" expected_exit_code="${4}"
  shift 4
  local work_dir line calls="" output actual_exit_code
  work_dir="$(mktemp -d)"
  mkfifo "${work_dir}/calls" "${work_dir}/replies"
  cp -R "${program_dir}" "${work_dir}/program"
  if [[ -n "${main:-}" ]]; then
    printf '%s' "${main}" > "${work_dir}/program/main.R"
  fi

  INTEROP_CALLS="${work_dir}/calls" INTEROP_REPLIES="${work_dir}/replies" \
    bin/run-program.sh "${work_dir}/program" > "${work_dir}/output" 2>&1 &
  local pid=$!

  exec 4<> "${work_dir}/replies" 3< "${work_dir}/calls"
  while IFS= read -r line <&3; do
    if [[ -z "${trace:-}" && "${line}" =~ ^@(line_started|variable_changed)$'\t' ]]; then
      continue
    fi
    calls+="${line}"$'\n'
    [[ "${line}" == @* ]] && continue
    printf '%b\n' "${1:-ok}" >&4
    shift || true
  done
  exec 3<&- 4>&-

  wait "${pid}"
  actual_exit_code=$?
  output="$(sed "s|${work_dir}/program/||g" "${work_dir}/output")"

  if [[ "${calls}" == "${expected_calls}" && "${output}" == "${expected_output}" && "${actual_exit_code}" == "${expected_exit_code}" ]]; then
    echo "${name}: passed"
  else
    echo "${name}: failed"
    echo "calls: expected $(printf '%q' "${expected_calls}"), got $(printf '%q' "${calls}")"
    echo "output: expected $(printf '%q' "${expected_output}"), got $(printf '%q' "${output}")"
    echo "exit code: expected ${expected_exit_code}, got ${actual_exit_code}"
    exit_code=1
  fi
}

check "calls carry their lines and replies reach the program" \
  "${launched}"$'program_started\t1\nmove\t3\ncan_move\t4\nturn_left\t5\n@stdout_written\t10\tfinished\\n\n' "" 3 \
  'ok' 'ok' 'ok\ttrue' 'ok'

check "a false reply takes the other branch" \
  "${launched}"$'program_started\t1\nmove\t3\ncan_move\t4\nturn_right\t7\n@stdout_written\t10\tfinished\\n\n' "" 3 \
  'ok' 'ok' 'ok\tfalse' 'ok'

check "an error reply stops the program with exit code 1" \
  "${launched}"$'program_started\t1\nmove\t3\n' "" 1 \
  'ok' 'error\tYou walked into a wall'

check "a done reply stops the program with exit code 0" \
  "${launched}"$'program_started\t1\nmove\t3\n' "" 0 \
  'ok' 'done'

main=$'source("maze.R")\n\nwalk <- function(steps) {\n  for (i in 1:steps) {\n    move()\n  }\n  steps\n}\n\nturn <- function() {\n  turns <- 0\n  turn_left()\n  turns <- turns + 1\n}\n\nwalked <- walk(2)\nturn()\nwalked <- walked + 1\n' \
trace=1 check "each line is sent before it runs, with the variables it changed" \
  "${launched}"$'@line_started\t1\nprogram_started\t1\n@line_started\t3\n@line_started\t10\n@line_started\t16\n@line_started\t4\n@variable_changed\t4\tsteps\t2\n@variable_changed\t4\ti\t1\n@line_started\t5\nmove\t5\n@line_started\t4\n@variable_changed\t4\ti\t2\n@line_started\t5\nmove\t5\n@line_started\t7\n@variable_changed\t16\twalked\t2\n@line_started\t17\n@line_started\t11\n@variable_changed\t11\tturns\t0\n@line_started\t12\nturn_left\t12\n@line_started\t13\n@variable_changed\t13\tturns\t1\n@line_started\t18\n@variable_changed\t18\twalked\t3\n' "" 0

main=$'source("maze.R")\n\nif (can_move()) {\n  x <- "a\\tb"\n} else if (can_move()) {\n  x <- list(a = 1)\n}\nx\n' \
trace=1 check "an else if is sent on its own line, and a value is written as R writes it" \
  "${launched}"$'@line_started\t1\nprogram_started\t1\n@line_started\t3\ncan_move\t3\n@line_started\t5\ncan_move\t5\n@line_started\t6\n@variable_changed\t6\tx\tlist(a = 1)\n@line_started\t8\n@stdout_written\t8\t$a\\n[1] 1\\n\\n\n' "" 0 \
  'ok' 'ok\tfalse' 'ok\ttrue'

main=$'source("maze.R")\n\nlook <- function(open) {\n  turn_left()\n  open\n}\n\nlook(can_move())\n' \
check "an argument that calls the world runs when the function reads it" \
  "${launched}"$'program_started\t1\nturn_left\t4\ncan_move\t5\n@stdout_written\t8\t[1] TRUE\\n\n' "" 0 \
  'ok' 'ok' 'ok\ttrue'

main=$'source("maze.R")\n\nif (isNamespaceLoaded("rlang")) quit(status = 2)\nif (!rlang::is_string("a")) quit(status = 3)\n' \
check "the tracer leaves rlang's namespace for the program to load" \
  "${launched}"$'program_started\t1\n' "" 0

main=$'source("maze.R")\n\nn <- 0\nrepeat {\n  n <- n + 1\n  if (n == 6000) move()\n}\n' \
check "the lines stop after 10,000, and the program carries on" \
  "${launched}"$'program_started\t1\n@lines_stopped\t6\nmove\t6\n' "" 0 \
  'ok' 'done'

main=$'source("maze.R")\n\nmove()\nif (can_move() {\n  move()\n}\n' check "a syntax error is sent as data" \
  "${launched}"$'@error_raised\tsyntax\t4\tsimpleError\tunexpected \'{\'\tfile\tmain.R\tstart_column\t16\traw\tError: main.R:4:16: unexpected \'{\'\\n3: move()\\n4: if (can_move() {\\n                  ^\n' \
  $'Error in source("main.R", keep.source = TRUE, print.eval = TRUE) : \n  main.R:4:16: unexpected \'{\'\n3: move()\n4: if (can_move() {\n                  ^\nCalls: local ... eval -> eval -> eval -> withCallingHandlers -> source\nExecution halted' 1

main=$'source("maze.R")\n\nsteps_left <- function(walls) {\n  10 + walls\n}\n\nwalk <- function() {\n  move()\n  steps <- steps_left("a")\n  steps\n}\n\nwalk()\n' check "an error is sent with the places in main.R that led to it" \
  "${launched}"$'program_started\t1\nmove\t8\n@error_raised\truntime\t4\tsimpleError\tnon-numeric argument to binary operator\tfile\tmain.R\traw\tError in 10 + walls : non-numeric argument to binary operator\n@error_frame_added\t4\tmain.R\tsteps_left\n@error_frame_added\t9\tmain.R\twalk\n@error_frame_added\t13\tmain.R\t\n' \
  $'Error in 10 + walls : non-numeric argument to binary operator\nCalls: local ... source -> withVisible -> eval -> eval -> walk -> steps_left\nExecution halted' 1

main=$'source("maze.R")\n\ntry(stop("caught"), silent = TRUE)\nsapply(1, function(n) stop("a\\tb\\nc\\\\d"))\n' check "an error that is caught is left out, and a field with a tab or a new line is escaped" \
  "${launched}"$'program_started\t1\n@error_raised\truntime\t4\tsimpleError\ta\\tb\\nc\\\\d\tfile\tmain.R\traw\tError in FUN(X[[i]], ...) : a\\tb\\nc\\\\d\n@error_frame_added\t4\tmain.R\tFUN\n@error_frame_added\t4\tmain.R\t\n' \
  $'Error in FUN(X[[i]], ...) : a\tb\nc\\d\nCalls: local ... withVisible -> eval -> eval -> sapply -> lapply -> FUN\nExecution halted' 1

main=$'source("maze.R")\n\nshout <- function(word) {\n  cat(toupper(word), "\\n")\n  nchar(word)\n}\n\nprint(shout("hi"))\nmove()\ninvisible(sapply(1:2, function(i) cat(i, "")))\ncat("\\n")\n' \
check "each print is sent with the line that printed it, before the next call" \
  "${launched}"$'program_started\t1\n@stdout_written\t4\tHI \\n\n@stdout_written\t8\t[1] 2\\n\nmove\t9\n@stdout_written\t10\t1 \n@stdout_written\t10\t2 \n@stdout_written\t11\t\\n\n' "" 0

main=$'source("maze.R")\n\ninvisible(c(cat("before"), move()))\n' \
check "text printed earlier in the same statement arrives before the call" \
  "${launched}"$'program_started\t1\n@stdout_written\t3\tbefore\nmove\t3\n' "" 0

main=$'source("maze.R")\n\ncat("one\\ttwo\\n")\nstop("oops")\n' \
check "text printed before an error is sent before R stops" \
  "${launched}"$'program_started\t1\n@stdout_written\t3\tone\\ttwo\\n\n@error_raised\truntime\t4\tsimpleError\toops\tfile\tmain.R\traw\tError in eval(ei, envir) : oops\n@error_frame_added\t4\tmain.R\t\n' $'Error in eval(ei, envir) : oops\nCalls: local ... withCallingHandlers -> source -> withVisible -> eval -> eval\nExecution halted' 1

main=$'source("maze.R")\n\nsink(tempfile())\ncat("hidden\\n")\nsink()\ncat("shown\\n")\n' \
check "the student's own sink keeps its output" \
  "${launched}"$'program_started\t1\n@stdout_written\t6\tshown\\n\n' "" 0

exit ${exit_code}
