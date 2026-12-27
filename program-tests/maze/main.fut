import "maze"

def walk (w: *world) : *world =
  let (w, _) =
    loop (w, free) = can_move w while free do
      let w = move w
      in can_move w
  in w

entry main (w: *world) : *world =
  let w = walk w
  let w = turn_left w
  in turn_right w
