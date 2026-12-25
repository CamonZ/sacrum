inductive Mode where
  | omitted | new | resume | resume_or_new | fork
  deriving Repr, DecidableEq

inductive Observation where
  | absent | missing | unauthorized | lookup_failed | harness | provider | usable
  deriving Repr, DecidableEq

inductive Decision where
  | fresh | resume | fork | error
  deriving Repr, DecidableEq

def decideSession : Mode → Observation → Decision
  | .omitted, _ | .new, _ => .fresh
  | .resume_or_new, .absent => .fresh
  | .resume, .usable | .resume_or_new, .usable => .resume
  | .fork, .usable => .fork
  | _, _ => .error

theorem explicitNew (o : Observation) : decideSession .new o = .fresh := by
  cases o <;> rfl

theorem strict (o : Observation) : decideSession .resume o ≠ .fresh := by
  cases o <;> decide

theorem freshIffAbsent (o : Observation) :
    decideSession .resume_or_new o = .fresh ↔ o = .absent := by
  cases o <;> decide

theorem continuationRequiresUsable (m : Mode) (o : Observation)
    (h : decideSession m o = .resume ∨ decideSession m o = .fork) :
    o = .usable := by
  cases m <;> cases o <;> simp [decideSession] at *

theorem missingFails (m : Mode) (h : m ≠ .new) (h' : m ≠ .omitted) :
    decideSession m .missing = .error := by
  cases m <;> simp_all [decideSession]

-- Histories are newest first. Only the authorized run contributes a source.
structure Visit where
  run : Nat
  role : Nat
  completed : Bool
  hasNative : Bool

def observe (history : List Visit) (run role : Nat) : Observation :=
  match history.find? (fun v => v.run == run && v.role == role && v.completed) with
  | none => .absent
  | some v => if v.hasNative then .usable else .missing

theorem unlinked (history : List Visit) (run role : Nat)
    (h : ∀ v ∈ history, v.run ≠ run) :
    decideSession .resume_or_new (observe history run role) = .fresh := by
  induction history with
  | nil => rfl
  | cons v rest ih =>
    have hv := h v (by simp)
    have hr := ih (fun w hw => h w (by simp [hw]))
    simpa [observe, hv] using hr

theorem failedIgnored (history : List Visit) (run role : Nat) (v : Visit)
    (h : v.completed = false) :
    observe (v :: history) run role = observe history run role := by
  simp [observe, h]

def main : IO Unit := do
  for m in [Mode.omitted, .new, .resume, .resume_or_new, .fork] do
    for o in [Observation.absent, .missing, .unauthorized, .lookup_failed, .harness, .provider, .usable] do
      IO.println s!"{repr m} {repr o} {repr (decideSession m o)}"
  -- An unrelated prior run and a failed first attempt precede the loop.
  let history : List Visit := [⟨1, 0, false, true⟩, ⟨0, 0, true, true⟩]
  for a in [false, true] do
    for b in [false, true] do
      let visits := [Visit.mk 1 0 a true, Visit.mk 1 1 b true] ++ history
      for destination in [0, 1] do
        for source in [0, 1] do
          let d := decideSession .resume_or_new (observe visits 1 source)
          IO.println s!"history {a} {b} {destination} {source} {repr d}"
