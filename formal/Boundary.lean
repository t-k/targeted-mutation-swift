import Std

def boundaryLT (x t : Int) : Prop := x < t
def boundaryLE (x t : Int) : Prop := x ≤ t
def boundaryGT (x t : Int) : Prop := x > t
def boundaryGE (x t : Int) : Prop := x ≥ t

theorem lt_le_bucket (x t : Int) :
    (¬ (boundaryLT x t ↔ boundaryLE x t)) ↔ x = t := by
  unfold boundaryLT boundaryLE
  omega

theorem gt_ge_bucket (x t : Int) :
    (¬ (boundaryGT x t ↔ boundaryGE x t)) ↔ x = t := by
  unfold boundaryGT boundaryGE
  omega

theorem lt_threshold_down (x t : Int) :
    (¬ (boundaryLT x t ↔ boundaryLT x (t - 1))) ↔ x = t - 1 := by
  unfold boundaryLT
  omega

theorem lt_threshold_up (x t : Int) :
    (¬ (boundaryLT x t ↔ boundaryLT x (t + 1))) ↔ x = t := by
  unfold boundaryLT
  omega

theorem ge_threshold_down (x t : Int) :
    (¬ (boundaryGE x t ↔ boundaryGE x (t - 1))) ↔ x = t - 1 := by
  unfold boundaryGE
  omega

theorem ge_threshold_up (x t : Int) :
    (¬ (boundaryGE x t ↔ boundaryGE x (t + 1))) ↔ x = t := by
  unfold boundaryGE
  omega

theorem le_threshold_down (x t : Int) :
    (¬ (boundaryLE x t ↔ boundaryLE x (t - 1))) ↔ x = t := by
  unfold boundaryLE
  omega

theorem le_threshold_up (x t : Int) :
    (¬ (boundaryLE x t ↔ boundaryLE x (t + 1))) ↔ x = t + 1 := by
  unfold boundaryLE
  omega

theorem gt_threshold_down (x t : Int) :
    (¬ (boundaryGT x t ↔ boundaryGT x (t - 1))) ↔ x = t := by
  unfold boundaryGT
  omega

theorem gt_threshold_up (x t : Int) :
    (¬ (boundaryGT x t ↔ boundaryGT x (t + 1))) ↔ x = t + 1 := by
  unfold boundaryGT
  omega
