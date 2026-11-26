import Std

namespace Coalescing

variable {α : Type}

def choose (left : Option α) (right : α) : α :=
  match left with
  | some value => value
  | none => right

def firstValue (items : List (Option α)) (fallback : α) : α :=
  items.foldr choose fallback

def dropAt : Nat → List (Option α) → List (Option α)
  | _, [] => []
  | 0, _ :: tail => tail
  | index + 1, head :: tail => head :: dropAt index tail

theorem drop_head (left : Option α) (right : List (Option α)) (fallback : α) :
    firstValue (dropAt 0 (left :: right)) fallback = firstValue right fallback := rfl

theorem keep_head (left : Option α) (right : List (Option α)) (fallback : α) (index : Nat) :
    firstValue (dropAt (index + 1) (left :: right)) fallback =
      choose left (firstValue (dropAt index right) fallback) := rfl

theorem one_pass_matches_prefix_suffix
    (front tail : List (Option α)) (removed : Option α) (fallback : α) :
    firstValue (dropAt front.length (front ++ removed :: tail)) fallback =
      firstValue front (firstValue tail fallback) := by
  induction front with
  | nil => rfl
  | cons head rest ih =>
      change choose head (firstValue (dropAt rest.length (rest ++ removed :: tail)) fallback) =
        choose head (firstValue rest (firstValue tail fallback))
      rw [ih]

end Coalescing
