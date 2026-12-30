#!/usr/bin/env sh

# Synopsis:
# Build the program in a folder once, so bin/run-program.sh can run it any number of times.

# Arguments:
# $1: path to the folder that holds the program, with main.fut as its Futhark file
#     and its host as one or more C files

# Output:
# The compilers' errors and warnings on the error output, and the exit code of the one that failed.
# The built program is left in the folder's build folder.

# Example:
# ./bin/build-program.sh path/to/program/folder/

if [ -z "$1" ]; then
    echo "usage: ./bin/build-program.sh path/to/program/folder/" >&2
    exit 1
fi

if [ -n "${INTEROP_CALLS:-}" ]; then
    printf '@launched\ttests.results_per_test\tprograms.stdout\tprograms.executed_lines\tprograms.structured_errors\n' > "${INTEROP_CALLS}"
fi

runner_dir=$(dirname "$(realpath "$0")")/..
program_dir=$(realpath "${1%/}") || exit 1
build_dir="${program_dir}/build"
cd "${program_dir}" || exit 1

# Symlink in the external packages, as bin/run.sh does
ln -sfn "/opt/test-runner/lib" "${program_dir}/lib"

# Check the code as it was written, so every error and warning shows the student's own text.
# An error is also sent on the calls pipe, as a syntax error if `futhark fmt` can't parse the code,
# and as a compile error if it can.
checked=$(futhark check main.fut 2>&1)
exit_code=$?
if [ -n "${checked}" ]; then
    printf '%s\n' "${checked}" >&2
fi
if [ ${exit_code} -ne 0 ]; then
    if [ -n "${INTEROP_CALLS:-}" ]; then
        kind=compile
        futhark fmt < main.fut > /dev/null 2>&1 || kind=syntax
        printf '%s\n' "${checked}" | awk -v kind="${kind}" -f "${runner_dir}/program/send-error.awk" >> "${INTEROP_CALLS}"
    fi
    exit ${exit_code}
fi

# The rest works on a copy, because the scripts below change what they are given.
copy_code() {
    if [ -d "${build_dir}" ]; then
        rm -r "${build_dir}"
    fi
    mkdir "${build_dir}" || exit 1
    cp ./*.fut ./*.c "${build_dir}/" || exit 1
    # The run reads the number of the student's lines, to leave out frames in the lines that the build adds.
    awk 'END { print NR }' main.fut > "${build_dir}/lines"
    ln -sfn "/opt/test-runner/lib" "${build_dir}/lib"

    # Futhark gives a function no way to learn the line it was called from.
    # A library that needs the line can put preprocess.sh in the folder.
    # It gets the path of the copy of the code and changes the copy.
    if [ -f preprocess.sh ]; then
        sh preprocess.sh "${build_dir}" >&2 || exit 1
    fi
}
copy_code

# To trace lines, the program runs in Futhark's interpreter, because the compiler
# may drop, merge and move the lines it traces.
# A library that can run there puts interpret.sh in the folder, and the script changes the copy to suit it.
# Then the build adds a trace to the start of each line, and copies in the relay that reads the traces.
# The Dockerfile compiles the relay, and a checkout without it compiles it here.
# The relay's server reads and checks the traced copy once, in Futhark's REPL, and every run uses it.
# If the server can't take the program, the copy is checked here, and each run starts the interpreter itself.
# If the traced copy doesn't compile, the program is compiled without line tracing.
if [ -f interpret.sh ]; then
    lines=$(awk 'END { print NR }' main.fut)
    if sh interpret.sh "${build_dir}" >&2 &&
        awk -v lines="${lines}" -f "${runner_dir}/program/trace-lines.awk" "${build_dir}/main.fut" > "${build_dir}/main.traced" &&
        mv "${build_dir}/main.traced" "${build_dir}/main.fut" &&
        { cp "${runner_dir}/program/relay" "${build_dir}/relay" 2> /dev/null ||
            gcc -O2 -w -o "${build_dir}/relay" "${runner_dir}/program/relay.c"; } &&
        { "${build_dir}/relay" --serve "$(command -v futhark)" "${build_dir}/main.fut" ||
            futhark check -w "${build_dir}/main.fut" > /dev/null 2>&1; }; then
        exit 0
    fi
    copy_code
fi

# A Futhark program is a set of entry points for a host to call, so it is compiled as a C library.
# The check above has printed the warnings, so this prints something only if it fails.
cd "${build_dir}" || exit 1
output=$(futhark c --library main.fut 2>&1)
exit_code=$?
if [ ${exit_code} -ne 0 ]; then
    printf '%s\n' "${output}" >&2
    exit ${exit_code}
fi

# Futhark has no way to call C.
# A library that needs to can put host.sh in the folder.
# It gets the path of the C that Futhark generated and changes it.
if [ -f "${program_dir}/host.sh" ]; then
    sh "${program_dir}/host.sh" "${build_dir}/main.c" >&2 || exit 1
fi

# The folder's C files are the host. One of them has the C main, and calls the entry points.
exec gcc -O1 -w -o program ./*.c -lm
