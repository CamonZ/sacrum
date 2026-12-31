-- `norm` returns none for a blank or overlong name and the canonical key otherwise.
variable {Name Key : Type} [DecidableEq Key]

abbrev Report (Name : Type) := List (Name × Bool)

def parse (norm : Name → Option Key) : Report Name → Option (Report Key)
  | [] => some []
  | (name, ready) :: rest =>
    match norm name, parse norm rest with
    | some key, some result =>
      if key ∈ result.map Prod.fst then none else some ((key, ready) :: result)
    | _, _ => none

def Normalizes (norm : Name → Option Key) (xs : Report Name) (r : Report Key) : Prop :=
  xs.map (fun e => (norm e.1).map (·, e.2)) = r.map some

-- A report is accepted exactly when every name is valid and all keys are distinct.
theorem parseIff (norm : Name → Option Key) (xs : Report Name) (r : Report Key) :
    parse norm xs = some r ↔ Normalizes norm xs r ∧ (r.map Prod.fst).Nodup := by
  induction xs generalizing r with
  | nil => cases r <;> simp [parse, Normalizes]
  | cons e rest ih =>
    obtain ⟨name, ready⟩ := e
    constructor
    · intro h
      simp only [parse] at h
      split at h
      · rename_i key result hk hr
        split at h
        · contradiction
        · rename_i fresh
          cases h
          have := (ih result).mp hr
          exact ⟨by simpa [Normalizes, hk] using this.1,
            List.nodup_cons.mpr ⟨fresh, this.2⟩⟩
      · contradiction
    · rintro ⟨hn, hd⟩
      cases r with
      | nil => simp [Normalizes] at hn
      | cons head tail =>
        simp only [Normalizes, List.map_cons, List.cons.injEq] at hn
        obtain ⟨hh, ht⟩ := hn
        rw [List.map_cons, List.nodup_cons] at hd
        have hr := (ih tail).mpr ⟨ht, hd.2⟩
        cases hk : norm name with
        | none => simp [hk] at hh
        | some key =>
          simp only [hk, Option.map_some, Option.some.injEq] at hh
          subst hh
          simpa [parse, hk, hr] using hd.1

-- Every stored readiness was reported under a spelling of that key.
theorem noInventedCapability (norm : Name → Option Key) (xs : Report Name) (r : Report Key)
    (h : parse norm xs = some r) (key : Key) (ready : Bool) (stored : (key, ready) ∈ r) :
    ∃ name, (name, ready) ∈ xs ∧ norm name = some key := by
  have hn := ((parseIff norm xs r).mp h).1
  have : some (key, ready) ∈ xs.map (fun e => (norm e.1).map (·, e.2)) := by
    rw [hn]; exact List.mem_map_of_mem stored
  obtain ⟨⟨name, value⟩, mem, eq⟩ := List.mem_map.mp this
  cases hk : norm name with
  | none => simp [hk] at eq
  | some found =>
    simp [hk] at eq
    obtain ⟨rfl, rfl⟩ := eq
    exact ⟨name, mem, hk⟩

omit [DecidableEq Key] in
theorem normalizesFilterMap (norm : Name → Option Key) (xs : Report Name) :
    (∀ e ∈ xs, (norm e.1).isSome) →
      Normalizes norm xs (xs.filterMap (fun e => (norm e.1).map (·, e.2))) := by
  induction xs with
  | nil => simp [Normalizes]
  | cons e rest ih =>
    intro valid
    obtain ⟨key, hk⟩ := Option.isSome_iff_exists.mp (valid e (by simp))
    have := ih (fun x hx => valid x (by simp [hx]))
    simpa [Normalizes, hk] using this

-- Map iteration order cannot change acceptance or the stored entries.
theorem orderIndependent (norm : Name → Option Key) (xs ys : Report Name) (r : Report Key)
    (same : xs.Perm ys) (h : parse norm xs = some r) :
    ∃ r', parse norm ys = some r' ∧ r.Perm r' := by
  let f := fun e : Name × Bool => (norm e.1).map (·, e.2)
  obtain ⟨hn, hd⟩ := (parseIff norm xs r).mp h
  have valid : ∀ e ∈ ys, (norm e.1).isSome := by
    intro e he
    have : f e ∈ r.map some := hn ▸ List.mem_map_of_mem (same.mem_iff.mpr he)
    obtain ⟨_, _, eq⟩ := List.mem_map.mp this
    cases hk : norm e.1 <;> simp [f, hk] at eq ⊢
  have hr : xs.filterMap f = r := by
    have := congrArg (List.filterMap id) (show xs.map f = r.map some from hn)
    simpa [List.filterMap_map] using this
  have perm : r.Perm (ys.filterMap f) := hr ▸ same.filterMap f
  exact ⟨_, (parseIff norm ys _).mpr
    ⟨normalizesFilterMap norm ys valid, (perm.map Prod.fst).nodup_iff.mp hd⟩, perm⟩

-- Negative control: merging collisions makes readiness depend on map order.
def lastWins (norm : Name → Option Key) (xs : Report Name) (key : Key) : Option Bool :=
  (xs.reverse.find? (fun e => norm e.1 = some key)).map Prod.snd

def lower : String → Option String
  | "Xcode" => some "xcode"
  | name => some name

theorem lastWinsViolates :
    lastWins lower [("xcode", false), ("Xcode", true)] "xcode" = some true ∧
    lastWins lower [("Xcode", true), ("xcode", false)] "xcode" = some false ∧
    parse lower [("xcode", false), ("Xcode", true)] = none ∧
    parse lower [("Xcode", true), ("xcode", false)] = none := by
  decide
