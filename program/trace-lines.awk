# Puts line and variable traces into a copy of main.fut, for the relay to read.
#
# Usage: awk -v lines=<the number of the student's lines> -f trace-lines.awk main.fut
#
# Each trace is a let that binds nothing, so every line stays where it was:
#
#   let w = (move_at 6) w
#
# becomes
#
#   let _ = #[trace(worlds_l6)] () let w = (move_at 6) w
#
# The interpreter prints "worlds_l6: ()" as it reaches the line. A value that a
# let gives a name is traced as worlds_v<line>_<name> at the start of the next
# let or in at the same depth, where the name is in scope. Loop variables are
# traced at the start of each turn of the loop, with the loop's line.
#
# The script reads the code as lines and tokens, not as Futhark, so it relies on
# the code being laid out as Futhark code usually is. If the traced copy doesn't
# compile, the build runs the program without line tracing.

# Replaces the inside of strings and characters with x, and removes a comment,
# so the rest of the script sees only code. The result is as long as the code.
function mask(s,    out, i, c, n, quote) {
  out = ""
  n = length(s)
  i = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "-" && substr(s, i + 1, 1) == "-") break
    if (c == "\"") {
      out = out c
      i++
      while (i <= n && substr(s, i, 1) != "\"") {
        if (substr(s, i, 1) == "\\") { out = out "x"; i++ }
        out = out "x"
        i++
      }
      if (i <= n) out = out "\""
      i++
      continue
    }
    # A quote starts a character only if it isn't part of a name, as in x' or 't.
    if (c == "'" && (i == 1 || substr(s, i - 1, 1) !~ /[A-Za-z0-9_']/)) {
      if (substr(s, i + 1, 1) == "\\" && substr(s, i + 3, 1) == "'") { out = out "'xx'"; i += 4; continue }
      if (substr(s, i + 2, 1) == "'") { out = out "'x'"; i += 3; continue }
    }
    out = out c
    i++
  }
  sub(/[ \t]+$/, "", out)
  return out
}

# Splits masked code into tokens: tok[1..ntok], with their start columns in at[].
function tokenize(s,    i, n, c, start) {
  ntok = 0
  n = length(s)
  i = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == " " || c == "\t") { i++; continue }
    start = i
    if (c ~ /[A-Za-z_]/) {
      while (i <= n && substr(s, i, 1) ~ /[A-Za-z0-9_']/) i++
    } else if (c ~ /[0-9]/) {
      while (i <= n && substr(s, i, 1) ~ /[A-Za-z0-9_.]/) i++
    } else if (c == "\"") {
      i++
      while (i <= n && substr(s, i, 1) != "\"") i++
      i++
    } else if (c ~ /[][(){},]/) {
      i++
    } else if (c == "'") {
      i++
      while (i <= n && substr(s, i, 1) ~ /[A-Za-z0-9_'x]/) i++
    } else {
      while (i <= n && substr(s, i, 1) ~ /[-+*\/%=<>!&|^~:.@#\\$?`]/) i++
      if (i == start) i++
    }
    ntok++
    tok[ntok] = substr(s, start, i - start)
    at[ntok] = start
  }
}

function is_name(t) { return t ~ /^[A-Za-z_][A-Za-z0-9_']*$/ && !(t in keyword) }

# The names a pattern binds, from tokens a..b, as a list with spaces between.
# A name after a colon is part of a type, until the next comma or closing bracket.
function pattern_names(a, b,    i, depth, typing, names, t, type_depth) {
  names = ""
  depth = 0
  typing = 0
  for (i = a; i <= b; i++) {
    t = tok[i]
    if (t == "(" || t == "[" || t == "{") { depth++; continue }
    if (t == ")" || t == "]" || t == "}") {
      depth--
      if (typing && depth < type_depth) typing = 0
      continue
    }
    if (t == ",") { if (typing && depth <= type_depth) typing = 0; continue }
    if (t == ":") { typing = 1; type_depth = depth; continue }
    if (typing) continue
    # Futhark refuses a use of a name that starts with _, so those are left out.
    if (t ~ /^_/ || !is_name(t)) continue
    # A field name in a record pattern, as in {x = a}, binds nothing itself.
    if (i < b && tok[i + 1] == "=") continue
    names = names " " t
  }
  return names
}

# The index of the first token t from a on that is outside brackets, or 0.
function find_outside(t, a,    i, depth) {
  depth = 0
  for (i = a; i <= ntok; i++) {
    if (tok[i] == "(" || tok[i] == "[" || tok[i] == "{") depth++
    else if (tok[i] == ")" || tok[i] == "]" || tok[i] == "}") depth--
    else if (tok[i] == t && depth == 0) return i
  }
  return 0
}

function find_equals(a) { return find_outside("=", a) }

function find_token(t, a,    i) {
  for (i = a; i <= ntok; i++) if (tok[i] == t) return i
  return 0
}

# The index of the first in from a on that ends a let, leaving out the in of "for x in xs", or 0.
function find_in(a,    i) {
  for (i = a; i <= ntok; i++) if (tok[i] == "in" && !(i > 2 && tok[i - 2] == "for")) return i
  return 0
}

function trace_of(tag, value) { return "let _ = #[trace(worlds_" tag ")] " value " " }

# The traces of the names in a list, with the line that set them.
function value_traces(line, names,    list, n, i, out) {
  out = ""
  n = split(names, list, " ")
  for (i = 1; i <= n; i++) out = out trace_of("v" line "_" list[i], list[i])
  return out
}

# The traces that go before the line marker: the values set by lets that have ended,
# and the parameters of the function or the variables of the loop that is starting.
function take_pending(indent, flush,    k, out) {
  out = ""
  for (k = 1; k <= npending; k++) {
    if (pending_indent[k] >= indent) {
      if (flush) out = out value_traces(pending_line[k], pending_names[k])
      pending_indent[k] = -1
    }
  }
  return out
}

function line_marker(i,    out) {
  out = body_values trace_of("l" i, "()") starting
  starting = ""
  body_values = ""
  return out
}

function remember(line, indent, names) {
  if (names == "") return
  npending++
  pending_line[npending] = line
  pending_indent[npending] = indent
  pending_names[npending] = names
}

# The parameters of a function header in tokens a..b, leaving out sizes, type
# parameters and anything whose type mentions the world.
function parameter_names(a, b,    i, depth, group, names, t, j, k) {
  names = ""
  i = a
  while (i <= b) {
    t = tok[i]
    if (t == "(") {
      depth = 1
      for (j = i + 1; j <= b && depth > 0; j++) {
        if (tok[j] == "(" || tok[j] == "[" || tok[j] == "{") depth++
        else if (tok[j] == ")" || tok[j] == "]" || tok[j] == "}") depth--
      }
      group = ""
      for (k = i + 1; k < j - 1; k++) group = group " " tok[k]
      if (group !~ /[ *]world/) names = names pattern_names(i + 1, j - 2)
      i = j
      continue
    }
    if (t == "[") {
      depth = 1
      for (j = i + 1; j <= b && depth > 0; j++) {
        if (tok[j] == "[") depth++
        else if (tok[j] == "]") depth--
      }
      i = j
      continue
    }
    if (t == ":") break
    if (is_name(t) && t !~ /^_/) names = names " " t
    i++
  }
  return names
}

BEGIN {
  split("def entry let in if then else loop for while do match case with type module val open import local include assert true false", words, " ")
  for (k in words) keyword[words[k]] = 1
  # After a line that ends with one of these, the next line starts an expression.
  split("= in do then else ->", words, " ")
  for (k in words) opens_expression[words[k]] = 1
}

FNR > lines { print; next }

{
  text = $0
  code = mask(text)
  tokenize(code)
  if (ntok == 0) { print text; next }

  first = tok[1]
  indent = at[1]

  # A declaration at the left edge starts a new top-level item.
  if (indent == 1 && first != "in" && first != "then" && first != "else" && first != "|" && first != ")") {
    k = 1
    if (first == "local") k = 2
    npending = 0
    starting = ""
    body_values = ""
    loop_line = 0
    in_function = 0
    if (tok[k] == "def" || tok[k] == "entry") {
      # A def with no parameters is a value that runs as the program loads, so it isn't traced.
      after = tok[k + 2]
      if (after != ":" && after != "=" && k + 2 <= ntok) in_function = 1
      if (k + 2 > ntok) in_function = 1
      if (in_function) {
        colon = find_outside(":", k + 2)
        equals = find_equals(k + 2)
        stop = ntok
        if (colon) stop = colon - 1
        else if (equals) stop = equals - 1
        params = parameter_names(k + 2, stop)
        starting = value_traces("FIRST", params)
        if (equals && equals < ntok) {
          # The body starts on the same line as the header.
          gsub(/worlds_vFIRST_/, "worlds_v" FNR "_", starting)
          position = at[equals] + 1
          text = substr(text, 1, position - 1) " " line_marker(FNR) "in" substr(text, position)
        }
      }
    } else {
      in_function = 0
    }
    previous_last = tok[ntok]
    print text
    next
  }

  if (!in_function) { print text; previous_last = tok[ntok]; next }

  gsub(/worlds_vFIRST_/, "worlds_v" FNR "_", starting)
  first_line_of_function = starting != ""
  insert_at = 0
  insert = ""
  last = tok[ntok]

  if (first == "let") {
    insert_at = indent
    insert = take_pending(indent, 1) line_marker(FNR)
    # The names this let binds are traced at the next let or in at its depth.
    equals = find_equals(2)
    one_line = 0
    if (equals && find_in(equals + 1)) one_line = 1
    function_binding = 0
    if (equals > 3 && is_name(tok[2])) {
      if (tok[3] == "[") {
        close_bracket = find_token("]", 3)
        if (close_bracket + 1 != equals) function_binding = 1
      } else if (tok[3] != ":") {
        function_binding = 1
      }
    }
    if (equals && !one_line && !function_binding && tok[equals + 1] != "\\") {
      if (tok[3] == "[" && is_name(tok[2])) names = " " tok[2]
      else names = pattern_names(2, equals - 1)
      remember(FNR, indent, names)
    }
  } else if (first == "in") {
    values = take_pending(indent, 1)
    if (ntok > 1) {
      insert = values line_marker(FNR) "in "
    } else if (values != "") {
      insert = values "in"
    }
    insert_at = at[1] + 2
    if (insert != "") insert = " " insert
  } else if ((first == "then" || first == "else") && ntok > 1) {
    take_pending(indent, 0)
    insert_at = at[1] + length(first)
    insert = " " line_marker(FNR) "in"
  } else if (first == "case" || first == "|") {
    take_pending(indent, 0)
    arrow = find_token("->", 2)
    if (arrow && arrow < ntok) {
      insert_at = at[arrow] + 2
      insert = " " line_marker(FNR) "in"
    }
  } else if (previous_last in opens_expression && first !~ /^[])},|]/ && !(first in keyword && first != "loop" && first != "if" && first != "match" && first != "assert")) {
    take_pending(indent, 0)
    insert_at = indent
    insert = line_marker(FNR) "in "
  }

  # A loop's variables are traced at the start of each turn, with the loop's line.
  where = find_token("loop", 1)
  if (where) {
    equals = find_equals(where + 1)
    loop_names = ""
    if (equals) loop_names = pattern_names(where + 1, equals - 1)
    for_at = find_token("for", where + 1)
    if (for_at && is_name(tok[for_at + 1]) && tok[for_at + 1] !~ /^_/) loop_names = loop_names " " tok[for_at + 1]
    do_at = find_token("do", where + 1)
    if (do_at && do_at < ntok) {
      # The loop's body starts on this line, so its marker is enough for the line,
      # unless the line also has to send the function's parameters.
      if (insert_at == indent && first != "let" && !first_line_of_function) insert = ""
      text = substr(text, 1, at[do_at] + 1) " " value_traces(FNR, loop_names) trace_of("l" FNR, "()") "in" substr(text, at[do_at] + 2)
    } else {
      body_values = value_traces(FNR, loop_names)
    }
  }

  if (insert != "") {
    text = substr(text, 1, insert_at - 1) insert substr(text, insert_at)
  }
  previous_last = last
  print text
}
