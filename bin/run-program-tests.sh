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
launched=$'@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.executed_lines\n'
exit_code=0

# Runs the program, answers each call with the next argument (or "ok" once
# they run out), and compares the calls, the output and the exit code.
# The lines and variables the program sends are left out of the calls, unless
# trace is set. If main is set, it replaces the program's main.R.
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

  exec 3< "${work_dir}/calls" 4> "${work_dir}/replies"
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
  output="$(cat "${work_dir}/output")"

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
  "${launched}"$'program_started\t1\nmove\t3\ncan_move\t4\nturn_left\t5\n' "finished" 3 \
  'ok' 'ok' 'ok\ttrue' 'ok'

check "a false reply takes the other branch" \
  "${launched}"$'program_started\t1\nmove\t3\ncan_move\t4\nturn_right\t7\n' "finished" 3 \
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
  "${launched}"$'@line_started\t1\nprogram_started\t1\n@line_started\t3\ncan_move\t3\n@line_started\t5\ncan_move\t5\n@line_started\t6\n@variable_changed\t6\tx\tlist(a = 1)\n@line_started\t8\n' "\$a"$'\n[1] 1' 0 \
  'ok' 'ok\tfalse' 'ok\ttrue'

main=$'source("maze.R")\n\nlook <- function(open) {\n  turn_left()\n  open\n}\n\nlook(can_move())\n' \
check "an argument that calls the world runs when the function reads it" \
  "${launched}"$'program_started\t1\nturn_left\t4\ncan_move\t5\n' "[1] TRUE" 0 \
  'ok' 'ok' 'ok\ttrue'

main=$'source("maze.R")\n\nif (isNamespaceLoaded("rlang")) quit(status = 2)\nif (!rlang::is_string("a")) quit(status = 3)\n' \
check "the tracer leaves rlang's namespace for the program to load" \
  "${launched}"$'program_started\t1\n' "" 0

main=$'source("maze.R")\n\nn <- 0\nrepeat {\n  n <- n + 1\n  if (n == 6000) move()\n}\n' \
check "the lines stop after 10,000, and the program carries on" \
  "${launched}"$'program_started\t1\n@lines_stopped\t6\nmove\t6\n' "" 0 \
  'ok' 'done'

exit ${exit_code}
