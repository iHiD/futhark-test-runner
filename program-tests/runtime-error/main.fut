import "maze"

def pick (steps: []i64) (i: i64) : i64 =
  steps[i]

entry main (w: *world) : *world =
  let w = move w
  in if pick [1, 2] 5 > 0 then turn_left w else w
