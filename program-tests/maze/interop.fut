-- A Futhark function can't do anything to the world outside it.
-- So a program gets the world as a value, and every function of a world's
-- library takes that value and gives back the world as it is after the call.
--
-- Futhark can't call C or open a file either. Each call goes through
-- interop_call below, and the build puts C in the place of its body.
-- The C is in interop.c, and it sends the call to the engine and reads the reply.

-- The number is the count of calls made so far, so no two calls get the same arguments.
-- The body is only there for the compiler to read: host.sh replaces it.
#[noinline]
def interop_call [n] [m] (calls: i32) (name: [n]u8) (line: i64) (arguments: [m]u8) (text: bool) : (i32, i64) =
  (calls + 1, line + i64.u8 (u8.sum name) + i64.u8 (u8.sum arguments) + i64.bool text)

-- One byte of the string that came back from the call that made this world.
#[noinline]
def interop_reply_byte (calls: i32) (index: i64) : u8 =
  u8.i64 (i64.i32 calls + index)

module interop : {
  -- The world a program acts in.
  -- A function that takes a `*world` uses it up, so the compiler refuses
  -- a program that uses a world from before a call.
  type world

  -- Sends one call and gives back the world after it, with the reply's value.
  -- A number comes back as it is, and a boolean as 1 or 0.
  -- `arguments` is each argument made with `int`, `bool` or `text`, joined with `++`.
  -- If the engine replies with an error, or says the scenario is complete, the program stops.
  val exec [n] [m] : (w: *world) -> (name: [n]u8) -> (line: i64) -> (arguments: [m]u8) -> (*world, i64)

  -- The same, for a function that gives back a string.
  val exec_string [n] [m] : (w: *world) -> (name: [n]u8) -> (line: i64) -> (arguments: [m]u8) -> (*world, []u8)

  val int : i64 -> []u8
  val bool : bool -> []u8
  val text [n] : [n]u8 -> []u8

  -- The host makes the first world and takes the last one.
  val start : i32 -> *world
  val finish : *world -> i32
} = {
  type world = i32

  def exec [n] [m] (w: world) (name: [n]u8) (line: i64) (arguments: [m]u8) : (world, i64) =
    interop_call w name line arguments false

  def exec_string [n] [m] (w: world) (name: [n]u8) (line: i64) (arguments: [m]u8) : (world, []u8) =
    let (w, length) = interop_call w name line arguments true
    in (w, tabulate length (interop_reply_byte w))

  -- Each argument has a tab in front of it.
  def text [n] (value: [n]u8) : []u8 =
    "\t" ++ value

  def bool (value: bool) : []u8 =
    if value then "\ttrue" else "\tfalse"

  def int (value: i64) : []u8 =
    let size = if value < 0 then 0u64 - u64.i64 value else u64.i64 value
    let digits = tabulate 20 (\i -> '0' + u8.u64 (size / 10 ** u64.i64 (19 - i) % 10))
    let zeros = loop zeros = 0 while zeros < 19 && digits[zeros] == '0' do zeros + 1
    in (if value < 0 then "\t-" else "\t") ++ drop zeros digits

  def start (calls: i32) : world = calls
  def finish (w: world) : i32 = w
}
