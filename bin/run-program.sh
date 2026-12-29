#!/usr/bin/env sh

# Synopsis:
# Run the program that bin/build-program.sh built, once.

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

# The program inherits this open end of the calls pipe, so a caller that reads
# the pipe until it closes also reads the program's calls.
if [ -n "${INTEROP_CALLS:-}" ]; then
    exec 9> "${INTEROP_CALLS}"
    printf '@launched\ttests.results_per_test\tprograms.stdout\tprograms.structured_errors\n' >&9
fi

cd "$1" || exit 1

if [ ! -x build/program ]; then
    echo "The program has not been built. Build it with bin/build-program.sh first." >&2
    exit 1
fi

# A runtime error is also sent on the calls pipe, after the program has stopped.
errors=$(mktemp) || exit 1
./build/program 2> "${errors}"
exit_code=$?
cat "${errors}" >&2
if [ ${exit_code} -ne 0 ] && [ -n "${INTEROP_CALLS:-}" ]; then
    awk -v kind=runtime -v lines="$(cat build/lines)" -f "${runner_dir}/program/send-error.awk" "${errors}" >&9
fi
rm "${errors}"
exit ${exit_code}
