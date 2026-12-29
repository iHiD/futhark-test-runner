#!/bin/sh

# The test runner's line tracing runs the program in Futhark's interpreter,
# because Futhark's compiler may drop, merge and move the lines it traces.
# The interpreter can't call C, so host.sh and interop.c can't connect it to the engine.
# A library that can run there puts interpret.sh in the folder.
# The test runner runs this with the path of its copy of the code, after preprocess.sh,
# and the script replaces interop.fut in the copy with a version for the interpreter.
# The test runner's relay runs the interpreter and reads what this version traces.

directory="$1"

cat > "${directory}/interop.fut" <<'FUTHARK'
-- The interop library for a program that runs in Futhark's interpreter.
-- The test runner's line tracing runs the program there, because the compiler
-- may drop, merge and move the lines it traces.
--
-- The interpreter can't call C, but it prints every #[trace] to the error output,
-- and io.loadbytes reads a file. So each call is traced as worlds_call, and the
-- reply is read from the named pipe replies/<n>, where n counts the calls made so far.
-- The test runner's relay reads the error output, sends the call to the engine
-- and writes the reply to the pipe. If the engine replies with an error, or says
-- the scenario is complete, the relay stops the program.

module interop : {
  type world
  val exec [n] [m] : (w: *world) -> (name: [n]u8) -> (line: i64) -> (arguments: [m]u8) -> (*world, i64)
  val exec_string [n] [m] : (w: *world) -> (name: [n]u8) -> (line: i64) -> (arguments: [m]u8) -> (*world, []u8)
  val int : i64 -> []u8
  val bool : bool -> []u8
  val text [n] : [n]u8 -> []u8
  val start : i32 -> *world
  val finish : *world -> i32
} = {
  -- The relay leaves out every value that is a record with this one field,
  -- so the world doesn't show among the student's variables.
  type world = {worlds_world: i32}

  def text [n] (value: [n]u8) : []u8 =
    "\t" ++ value

  def bool (value: bool) : []u8 =
    if value then "\ttrue" else "\tfalse"

  def int (value: i64) : []u8 =
    let size = if value < 0 then 0u64 - u64.i64 value else u64.i64 value
    let digits = tabulate 20 (\i -> '0' + u8.u64 (size / 10 ** u64.i64 (19 - i) % 10))
    let zeros = loop zeros = 0 while zeros < 19 && digits[zeros] == '0' do zeros + 1
    in (if value < 0 then "\t-" else "\t") ++ drop zeros digits

  -- The reply is "ok", or "ok", a tab and the value.
  def call [n] [m] (w: world) (name: [n]u8) (line: i64) (arguments: [m]u8) : (world, []u8) =
    let _ = #[trace(worlds_call)] (name ++ int line ++ arguments)
    -- A long value goes over several lines, so this line marks the end of the call.
    let _ = #[trace(worlds_end)] ()
    let reply = io.loadbytes ("replies/" ++ drop 1 (int (i64.i32 w.worlds_world)))
    in ({worlds_world = w.worlds_world + 1}, drop (i64.min 3 (length reply)) reply)

  -- A number comes back as it is, and a boolean as 1 or 0.
  def exec [n] [m] (w: world) (name: [n]u8) (line: i64) (arguments: [m]u8) : (world, i64) =
    let (w, value) = call w name line arguments
    let size = length value
    let number =
      if size > 0 && value[0] == 't' then 1
      else if size > 0 && value[0] == 'f' then 0
      else
        let negative = size > 0 && value[0] == '-'
        let digits = loop total = 0i64 for i < size do
          if value[i] >= '0' && value[i] <= '9' then total * 10 + i64.u8 (value[i] - '0') else total
        in if negative then -digits else digits
    in (w, number)

  def exec_string [n] [m] (w: world) (name: [n]u8) (line: i64) (arguments: [m]u8) : (world, []u8) =
    call w name line arguments

  -- The relay starts sending lines once the program's main is about to run,
  -- so the lines of top-level values, which run as the program loads, are left out.
  def start (calls: i32) : world =
    let _ = #[trace(worlds_start)] ()
    in {worlds_world = calls}

  def finish (w: world) : i32 = w.worlds_world
}
FUTHARK
