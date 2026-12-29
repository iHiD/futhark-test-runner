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

cd "$1" || exit 1

# bin/build-program.sh leaves the relay if the program runs in Futhark's interpreter with its lines traced,
# and the compiled program if it doesn't.
features='tests.results_per_test\tprograms.stdout'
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

if [ -x build/relay ]; then
    exec ./build/relay "$(command -v futhark)" "${PWD}/build/main.fut"
fi
exec ./build/program
