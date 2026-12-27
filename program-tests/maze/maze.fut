-- Import this file to act in the world.
--
-- Your program gets the world as a value, and each function here takes the world
-- and gives back the world as it is after the call. A function that answers a
-- question gives back the world and the answer.
--
-- Each function has a twin that ends in `_at` and takes the line of the call.
-- The build writes the twin in place of each use in your code, so every call carries its line.

local import "interop"

-- The world. A function uses up the world you give it (the `*` says so),
-- so always carry on with the world it gives back.
type world = interop.world

-- Moves the character one cell forward.
def move_at (line: i64) (w: *world) : *world =
  (interop.exec w "move" line "").0

def move (w: *world) : *world =
  move_at 0 w

-- Turns the character 90 degrees to its left.
def turn_left_at (line: i64) (w: *world) : *world =
  (interop.exec w "turn_left" line "").0

def turn_left (w: *world) : *world =
  turn_left_at 0 w

-- Turns the character 90 degrees to its right.
def turn_right_at (line: i64) (w: *world) : *world =
  (interop.exec w "turn_right" line "").0

def turn_right (w: *world) : *world =
  turn_right_at 0 w

-- Says whether the cell ahead of the character is free.
def can_move_at (line: i64) (w: *world) : (*world, bool) =
  let (w, value) = interop.exec w "can_move" line ""
  in (w, value != 0)

def can_move (w: *world) : (*world, bool) =
  can_move_at 0 w

-- Says whether the cell to the character's left is free.
def can_turn_left_at (line: i64) (w: *world) : (*world, bool) =
  let (w, value) = interop.exec w "can_turn_left" line ""
  in (w, value != 0)

def can_turn_left (w: *world) : (*world, bool) =
  can_turn_left_at 0 w

-- Says whether the cell to the character's right is free.
def can_turn_right_at (line: i64) (w: *world) : (*world, bool) =
  let (w, value) = interop.exec w "can_turn_right" line ""
  in (w, value != 0)

def can_turn_right (w: *world) : (*world, bool) =
  can_turn_right_at 0 w
