structure Request where
  enabled : Bool
  wellFormed : Bool
  owned : Bool
  online : Bool

structure Outcome where
  resolved : Bool
  queries : Nat
  lookups : Nat
  deriving DecidableEq

def ungated (r : Request) : Outcome :=
  if !r.wellFormed then ⟨false, 0, 0⟩
  else if !r.owned then ⟨false, 1, 0⟩
  else ⟨r.online, 1, 1⟩

def gated (r : Request) : Outcome :=
  if r.enabled then ungated r else ⟨false, 0, 0⟩

theorem disabledMakesNoCalls (r : Request) (h : r.enabled = false) :
    gated r = ⟨false, 0, 0⟩ := by
  simp [gated, h]

theorem enabledUnchanged (r : Request) (h : r.enabled = true) :
    gated r = ungated r := by
  simp [gated, h]

theorem resolvesOnlyCurrentOwner (r : Request) :
    (gated r).resolved = true ↔
      r.enabled = true ∧ r.wellFormed = true ∧ r.owned = true ∧ r.online = true := by
  rcases r with ⟨enabled, wellFormed, owned, online⟩
  cases enabled <;> cases wellFormed <;> cases owned <;> cases online <;> decide

-- Negative control: without the gate a disabled request reaches both lookups.
theorem ungatedViolates :
    ∃ r : Request, r.enabled = false ∧ (ungated r).queries = 1 ∧ (ungated r).lookups = 1 :=
  ⟨⟨false, true, true, true⟩, by decide⟩
