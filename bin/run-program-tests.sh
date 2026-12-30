#!/usr/bin/env sh

# Synopsis:
# Test bin/build-program.sh and bin/run-program.sh by building the programs in
# program-tests/ and running them with a stand-in for the caller on the other
# end of the two named pipes.

# Output:
# Outputs what differs from the expected calls, output and exit codes.

# Example:
# ./bin/run-program-tests.sh

exit_code=0
work_dir=$(mktemp -d)

# Copies a program's folder to a place the build can write to, and builds it.
# A folder that imports the maze without its own copy of the library uses the one in program-tests/maze.
# The build's events go to a file in place of the calls pipe.
# $1: program
build_program() {
    cp -r "program-tests/$1" "${work_dir}/$1"
    if [ ! -f "program-tests/$1/maze.fut" ] && grep -q '^import "maze"' "program-tests/$1/main.fut"; then
        for file in program-tests/maze/*; do
            [ "$(basename "${file}")" = main.fut ] || cp "${file}" "${work_dir}/$1/"
        done
    fi
    INTEROP_CALLS="${work_dir}/build-calls" bin/build-program.sh "${work_dir}/$1" > "${work_dir}/build-output" 2>&1
    build_exit_code=$?
}

# Runs the built program, records each call as name:line, and answers each one.
# The program can move twice, and the test chooses the reply to turn_left.
# $1: program
# $2: reply to turn_left
run_program() {
    pipes=$(mktemp -d)
    mkfifo "${pipes}/calls" "${pipes}/replies"
    : > "${work_dir}/received"

    INTEROP_CALLS="${pipes}/calls" INTEROP_REPLIES="${pipes}/replies" \
        bin/run-program.sh "${work_dir}/$1" > "${work_dir}/output" 2>&1 &
    program=$!

    # A program that never opens the pipes would leave these opens waiting, so they run in the background.
    (
        exec 3< "${pipes}/calls" 4> "${pipes}/replies"
        moves=0
        while IFS="$(printf '\t')" read -r name line <&3; do
            echo "${name}:${line}" >> "${work_dir}/received"
            case "${name}" in @*) continue ;; esac
            case "${name}" in
                can_move)
                    if [ "${moves}" -lt 2 ]; then printf 'ok\ttrue\n' >&4; else printf 'ok\tfalse\n' >&4; fi
                    ;;
                move)
                    moves=$((moves + 1))
                    printf 'ok\n' >&4
                    ;;
                turn_left) printf '%b\n' "$2" >&4 ;;
                *) printf 'ok\n' >&4 ;;
            esac
        done
    ) &
    caller=$!

    wait "${program}"
    program_exit_code=$?
    kill "${caller}" 2> /dev/null
    wait "${caller}" 2> /dev/null
    received=$(tr '\n' ' ' < "${work_dir}/received")
    output=$(cat "${work_dir}/output")
}

check() {
    if [ "$2" != "$3" ]; then
        echo "$1: expected '$3', got '$2'"
        exit_code=1
    fi
}

# Each line sends @line_started before it runs, and the loop sends the value of free at the start of each turn.
# The world is never sent as a variable.
free_is_true="$(printf '@variable_changed:5\tfree\ttrue')"
calls_to_the_turn="$(printf '@launched:tests.results_per_test\tprograms.stdout\tprograms.structured_errors\tprograms.executed_lines') program_started:0 @line_started:11 @line_started:4 @line_started:5 can_move:5 ${free_is_true} @line_started:6 move:6 @line_started:7 can_move:7 ${free_is_true} @line_started:6 move:6 @line_started:7 can_move:7 @line_started:8 @line_started:12 turn_left:12 "

echo "maze: one build, then three runs of it"
build_program maze
check "maze: build exit code" "${build_exit_code}" 0
check "maze: build output" "$(cat "${work_dir}/build-output")" ""
# The runs below would fail if they needed the folder's code, because only the build folder is left.
# The program runs in Futhark's interpreter, which reads the traced copy of the code in the build folder.
rm "${work_dir}"/maze/*.fut "${work_dir}"/maze/*.c "${work_dir}"/maze/build/*.c
check "maze: build leaves the relay" "$(ls "${work_dir}/maze/build/relay")" "${work_dir}/maze/build/relay"
# The runs below go to the relay's server, which runs the program in Futhark's REPL.
check "maze: build starts the server" "$(ls "${work_dir}/maze/build/server.sock")" "${work_dir}/maze/build/server.sock"

run_program maze 'ok'
check "maze, ok: calls" "${received}" "${calls_to_the_turn}@line_started:13 turn_right:13 "
check "maze, ok: output" "${output}" ""
check "maze, ok: exit code" "${program_exit_code}" 0

run_program maze 'done'
check "maze, done: calls" "${received}" "${calls_to_the_turn}"
check "maze, done: output" "${output}" ""
check "maze, done: exit code" "${program_exit_code}" 0

run_program maze 'error\tYou walked into a wall'
check "maze, error: calls" "${received}" "${calls_to_the_turn}"
check "maze, error: output" "${output}" ""
check "maze, error: exit code" "${program_exit_code}" 1

echo "maze: a run with no server starts the interpreter itself"
rm "${work_dir}/maze/build/server.sock"
run_program maze 'ok'
check "maze, no server: calls" "${received}" "${calls_to_the_turn}@line_started:13 turn_right:13 "
check "maze, no server: output" "${output}" ""
check "maze, no server: exit code" "${program_exit_code}" 0

echo "does-not-compile: the build fails and names the line"
build_program does-not-compile
check "does-not-compile: build exit code" "${build_exit_code}" 2
if ! grep -q '^Error at main.fut:5:' "${work_dir}/build-output"; then
    echo "does-not-compile: the build's output doesn't name line 5"
    cat "${work_dir}/build-output"
    exit_code=1
fi

# The type error is sent as a compile error, with its place in main.fut, and a frame-less message.
expected_error="$(printf '@error_raised\tcompile\t5\t\tCannot apply "double" to ""three"" (invalid type).\\nExpected: i64\\nActual:   []u8\tfile\tmain.fut\tstart_column\t10\tend_line\t5\tend_column\t17\traw\t')"
check "does-not-compile: build event" "$(grep '^@error_raised' "${work_dir}/build-calls" | cut -c1-${#expected_error})" "${expected_error}"

echo "does-not-compile: a run of a program that was never built"
run_program does-not-compile 'ok'
check "does-not-compile: run exit code" "${program_exit_code}" 1
check "does-not-compile: calls" "${received}" ""

echo "runtime-error: an index out of bounds is sent with the frames in main.fut"
build_program runtime-error
check "runtime-error: build exit code" "${build_exit_code}" 0
run_program runtime-error 'ok'
check "runtime-error: exit code" "${program_exit_code}" 1
check "runtime-error: error events" "$(grep -o '@error_raised:runtime	4		Index \[5\] out of bounds for array of shape \[2\]\.	file	main\.fut' "${work_dir}/received")" "$(printf '@error_raised:runtime\t4\t\tIndex [5] out of bounds for array of shape [2].\tfile\tmain.fut')"
# The compiler inlines pick, so the backtrace may or may not have the frame on line 8.
check "runtime-error: innermost frame" "$(grep '^@error_frame_added' "${work_dir}/received" | head -1)" "$(printf '@error_frame_added:4\tmain.fut')"
check "runtime-error: output" "$(grep -c '^Index \[5\] out of bounds for array of shape \[2\]\.$' "${work_dir}/output")" 1

if [ ${exit_code} -eq 0 ]; then
    echo "run-program tests passed"
fi

exit ${exit_code}
