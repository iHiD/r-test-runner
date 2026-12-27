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
launched=$'@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.structured_errors\n'
exit_code=0

# Runs the program, answers each call with the next argument (or "ok" once
# they run out), and compares the calls, the output and the exit code.
# If main is set, it replaces the program's main.R.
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

main=$'source("maze.R")\n\nmove()\nif (can_move() {\n  move()\n}\n' check "a syntax error is sent as data" \
  "${launched}"$'@error_raised\tsyntax\t4\tsimpleError\tunexpected \'{\'\tfile\tmain.R\tstart_column\t16\traw\tError: main.R:4:16: unexpected \'{\'\\n3: move()\\n4: if (can_move() {\\n                  ^\n' \
  $'Error in source(main, keep.source = TRUE, print.eval = TRUE) : \n  main.R:4:16: unexpected \'{\'\n3: move()\n4: if (can_move() {\n                  ^\nCalls: local ... eval -> eval -> eval -> withCallingHandlers -> source\nExecution halted' 1

main=$'source("maze.R")\n\nsteps_left <- function(walls) {\n  10 + walls\n}\n\nwalk <- function() {\n  move()\n  steps <- steps_left("a")\n  steps\n}\n\nwalk()\n' check "an error is sent with the places in main.R that led to it" \
  "${launched}"$'program_started\t1\nmove\t8\n@error_raised\truntime\t4\tsimpleError\tnon-numeric argument to binary operator\tfile\tmain.R\traw\tError in 10 + walls : non-numeric argument to binary operator\n@error_frame_added\t4\tmain.R\tsteps_left\n@error_frame_added\t9\tmain.R\twalk\n@error_frame_added\t13\tmain.R\t\n' \
  $'Error in 10 + walls : non-numeric argument to binary operator\nCalls: local ... source -> withVisible -> eval -> eval -> walk -> steps_left\nExecution halted' 1

main=$'source("maze.R")\n\ntry(stop("caught"), silent = TRUE)\nsapply(1, function(n) stop("a\\tb\\nc\\\\d"))\n' check "an error that is caught is left out, and a field with a tab or a new line is escaped" \
  "${launched}"$'program_started\t1\n@error_raised\truntime\t4\tsimpleError\ta\\tb\\nc\\\\d\tfile\tmain.R\traw\tError in FUN(X[[i]], ...) : a\\tb\\nc\\\\d\n@error_frame_added\t4\tmain.R\tFUN\n@error_frame_added\t4\tmain.R\t\n' \
  $'Error in FUN(X[[i]], ...) : a\tb\nc\\d\nCalls: local ... withVisible -> eval -> eval -> sapply -> lapply -> FUN\nExecution halted' 1

exit ${exit_code}
