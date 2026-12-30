#!/usr/bin/env sh

# Synopsis:
# Run the program that bin/build-program.sh built, once.
# A program with its lines traced runs in Futhark's interpreter, through the relay in build/relay.

# Arguments:
# $1: path to the folder that holds the built program

# The caller sets INTEROP_CALLS and INTEROP_REPLIES to the paths of two named
# pipes, and the program's host uses them.

# Output:
# The program's output, error output and exit code.

# Example:
# INTEROP_CALLS=/tmp/calls INTEROP_REPLIES=/tmp/replies ./bin/run-program.sh path/to/program/folder/

if [ -z "$1" ]; then
    echo "usage: ./bin/run-program.sh path/to/program/folder/" >&2
    exit 1
fi

runner_dir=$(dirname "$(realpath "$0")")/..
cd "$1" || exit 1

# bin/build-program.sh leaves the relay if the program runs in Futhark's interpreter with its lines traced,
# and the compiled program if it doesn't.
features='tests.results_per_test\tprograms.stdout\tprograms.structured_errors'
if [ -x build/relay ]; then
    features="${features}\tprograms.executed_lines"
elif [ ! -x build/program ]; then
    echo "The program has not been built. Build it with bin/build-program.sh first." >&2
    exit 1
fi

# The program inherits this open end of the calls pipe, so a caller that reads
# the pipe until it closes also reads the program's calls.
if [ -n "${INTEROP_CALLS:-}" ]; then
    exec 9> "${INTEROP_CALLS}"
    printf "@launched\t${features}\n" >&9
fi

# A runtime error is also sent on the calls pipe, after the program has stopped.
errors=$(mktemp) || exit 1
if [ -x build/relay ]; then
    ./build/relay "$(command -v futhark)" "${PWD}/build/main.fut" 2> "${errors}"
else
    ./build/program 2> "${errors}"
fi
exit_code=$?
cat "${errors}" >&2
if [ ${exit_code} -ne 0 ] && [ -n "${INTEROP_CALLS:-}" ]; then
    awk -v kind=runtime -v lines="$(cat build/lines)" -f "${runner_dir}/program/send-error.awk" "${errors}" >&9
fi
rm "${errors}"
exit ${exit_code}
