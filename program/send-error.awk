# Turns an error that Futhark printed into @error_raised and @error_frame_added events.
#
# Usage: awk -v kind=<syntax, compile or runtime> [-v lines=<the number of the student's lines>] -f send-error.awk <the error output>
#
# Futhark prints a compile error as "Error at main.fut:5:10-17:" and the message.
# The interpreter prints a runtime error as "Error at", the frames, then the message,
# and a compiled program prints "Error: <message>", "Backtrace:", then the frames.
# A frame is "-> #0  main.fut:2:3-8", innermost first. Warnings before the error are left out.
# The build adds an entry point after the student's last line, so a frame after that line is left out.
# If the output has no error, the script prints nothing.

function escape(s) {
  gsub(/\\/, "\\\\", s)
  gsub(/\t/, "\\t", s)
  gsub(/\r/, "\\r", s)
  gsub(/\n/, "\\n", s)
  return s
}

# Reads "main.fut:5:10-17" or "main.fut:5:10-6:3" into the place[] array.
function read_place(text,    parts, n, range) {
  delete place
  n = split(text, parts, ":")
  if (n < 3) return 0
  place["file"] = parts[1]
  place["line"] = parts[2] + 0
  if (n >= 4) {
    # The range ends on another line.
    split(parts[3], range, "-")
    place["start_column"] = range[1] + 0
    place["end_line"] = range[2] + 0
    place["end_column"] = parts[4] + 0
  } else {
    split(parts[3], range, "-")
    place["start_column"] = range[1] + 0
    place["end_line"] = place["line"]
    place["end_column"] = (range[2] == "" ? range[1] : range[2]) + 0
  }
  return 1
}

!started && /^Error/ {
  started = 1
  raw = $0
  header = $0
  if (header ~ /^Error: /) {
    message = substr(header, 8)
  } else if (header ~ /^Error at [^ ]+:[0-9]+:/) {
    where = substr(header, 10)
    sub(/:$/, "", where)
    if (read_place(where) && place["file"] ~ /(^|\/)main\.fut$/) {
      error_line = place["line"]
      error_place = "\tfile\tmain.fut\tstart_column\t" place["start_column"] "\tend_line\t" place["end_line"] "\tend_column\t" place["end_column"]
    }
  }
  next
}

!started { next }

# Futhark ends a compile error with a request to report confusing messages.
/^If you find this error message confusing/ { finished = 1 }
finished { next }

{ raw = raw "\n" $0 }

/^(-> )? *#[0-9]+ +[^ ]+:[0-9]+:/ {
  frame = $0
  sub(/^(-> )? *#[0-9]+ +/, "", frame)
  if (read_place(frame) && place["file"] ~ /(^|\/)main\.fut$/ && (lines == "" || place["line"] <= lines + 0)) {
    frames++
    frame_line[frames] = place["line"]
    if (error_line == "") error_line = place["line"]
  }
  next
}

/^Backtrace:$/ || /^$/ { next }

{ message = (message == "" ? $0 : message "\n" $0) }

END {
  if (!started) exit
  sub(/\n+$/, "", raw)
  # A runtime error's columns are those of the build's copy of the code, which the build changes.
  if (kind == "runtime") error_place = "\tfile\tmain.fut"
  printf "@error_raised\t%s\t%s\t\t%s%s\traw\t%s\n", kind, error_line, escape(message), error_place, escape(raw)
  for (i = 1; i <= frames; i++) printf "@error_frame_added\t%s\tmain.fut\t\n", frame_line[i]
}
