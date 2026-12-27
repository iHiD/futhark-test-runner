#!/bin/sh

# Futhark gives a function no way to learn the line it was called from.
# So each of a world's functions has a twin that takes the line, such as move_at,
# and this script rewrites move on line 7 into (move_at 7).
# It also gives the copy of main.fut the entry point that the host calls.
# The test runner's bin/build-program.sh runs this with the path of its copy of the code,
# after it has checked the code as the student wrote it.

directory="$1"

# The names that have a twin, from every file that defines one.
names=$(sed -n 's/^def \([a-z_][A-Za-z0-9_]*\)_at .*/\1/p' "${directory}"/*.fut | tr '\n' ' ')

for file in "${directory}"/*.fut; do
  awk -v names="${names}" '
  BEGIN {
    count = split(names, list, " ")
    for (i = 1; i <= count; i++) twin[list[i]] = 1
    # A name after one of these words is being given a meaning, not used.
    split("def entry let val type module loop for case \\", words, " ")
    for (i in words) defines[words[i]] = 1
  }

  # The first pass finds the names that this file gives a meaning of its own with def, entry
  # or let, which are the student'"'"'s own, and the names it gives to modules.
  NR == FNR {
    line = $0
    while (match(line, /(^|[^A-Za-z0-9_'"'"'])(def|entry|let) +[a-z_][A-Za-z0-9_'"'"']*/)) {
      name = substr(line, RSTART, RLENGTH)
      line = substr(line, RSTART + RLENGTH)
      sub(/^.*(def|entry|let) +/, "", name)
      own[name] = 1
    }
    if (match($0, /module +[A-Za-z_][A-Za-z0-9_'"'"']* *=/)) {
      name = substr($0, RSTART, RLENGTH)
      sub(/^module +/, "", name)
      sub(/ *=$/, "", name)
      modules[name] = 1
    }
    next
  }

  {
    rest = $0
    out = ""
    previous = ""
    while (rest != "") {
      if (substr(rest, 1, 2) == "--") {
        out = out rest
        break
      }
      if (match(rest, /^"([^"\\]|\\.)*"?/) || match(rest, /^'"'"'([^'"'"'\\]|\\.)'"'"'/) ||
          match(rest, /^[0-9][A-Za-z0-9_]*(\.[0-9][A-Za-z0-9_]*)?/) || match(rest, /^[ \t]+/)) {
        token = substr(rest, 1, RLENGTH)
        if (token !~ /^[ \t]/) previous = token
        out = out token
        rest = substr(rest, RLENGTH + 1)
        continue
      }
      if (match(rest, /^[A-Za-z_][A-Za-z0-9_'"'"']*(\.[A-Za-z_][A-Za-z0-9_'"'"']*)*/)) {
        token = substr(rest, 1, RLENGTH)
        rest = substr(rest, RLENGTH + 1)
        parts = split(token, part, ".")
        name = part[parts]
        known = parts == 1 || (parts == 2 && (part[1] in modules))
        # A name with = after it is a field of a record, or an argument that has a name.
        if ((name in twin) && known && !(parts == 1 && (name in own)) && !(previous in defines) && rest !~ /^ *=[^=]/)
          token = "(" token "_at " FNR ")"
        previous = token
        out = out token
        continue
      }
      previous = substr(rest, 1, 1)
      out = out previous
      rest = substr(rest, 2)
    }
    print out
  }
  ' "${file}" "${file}" > "${file}.lines" || exit 1
  mv "${file}.lines" "${file}"
done

# The host can only call an entry point, and it can't make a world.
# These lines go after the last line of the code, so no line number changes.
cat >> "${directory}/main.fut" <<'FUTHARK'

local module interop_host = import "interop"
entry interop_run (calls: i32) : i32 =
  interop_host.interop.finish (main (interop_host.interop.start calls))
FUTHARK
