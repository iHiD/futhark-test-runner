#!/bin/sh

# Futhark has no way to call C, and the pipes can only be reached from C.
# So interop.fut has two functions that are only there to be replaced,
# and this script replaces them in the C that Futhark generates.
# Each one's body becomes a call to the C function of the same name in interop.c.
# The test runner's bin/build-program.sh runs this with the path of the generated C file.
#
# Futhark adds a number to every name, as in futrts_interop_call_6853 and line_7185,
# and chooses the order of the parameters, so the script finds each parameter by its name.
# This was written against the C that Futhark 1.0.1 generates.

file="$1"

awk '
function parameter(name) {
  if (!match($0, "[ *]" name "_[0-9]+[,)]")) {
    print "host.sh: the generated C has no parameter named " name " in: " $0 > "/dev/stderr"
    failed = 1
    exit 1
  }
  return substr($0, RSTART + 1, RLENGTH - 2)
}

# The world and the value come back through two pointers, which have different types.
function output(type) {
  if (!match($0, type " \\*out_prim_out_[0-9]+")) {
    print "host.sh: the generated C has no " type " output in: " $0 > "/dev/stderr"
    failed = 1
    exit 1
  }
  return substr($0, RSTART + length(type) + 2, RLENGTH - length(type) - 2)
}

/^FUTHARK_FUN_ATTR int futrts_interop_call_[0-9]+\(.*\)$/ {
  print "int interop_call(const unsigned char *, int64_t, const unsigned char *, int64_t, int32_t, int64_t, bool, int32_t *, int64_t *);"
  print $0
  print "{"
  print "    (void) ctx;"
  print "    return interop_call(" parameter("name_mem") ".mem, " parameter("n") ", " parameter("arguments_mem") ".mem, " parameter("m") ", " parameter("calls") ", " parameter("line") ", " parameter("text") ", " output("int32_t") ", " output("int64_t") ");"
  print "}"
  sub(/futrts_interop_call_/, "futrts_interop_call_replaced_")
  replaced++
}

/^FUTHARK_FUN_ATTR int futrts_interop_reply_byte_[0-9]+\(.*\)$/ {
  print "int interop_reply_byte(int32_t, int64_t, int8_t *);"
  print $0
  print "{"
  print "    (void) ctx;"
  print "    return interop_reply_byte(" parameter("calls") ", " parameter("index") ", " parameter("out_prim_out") ");"
  print "}"
  sub(/futrts_interop_reply_byte_/, "futrts_interop_reply_byte_replaced_")
}

{ print }

END { exit failed }
' "${file}" > "${file}.host" || exit 1
mv "${file}.host" "${file}"
