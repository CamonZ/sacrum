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

-- Each source carries the latest native turn in its run and root.
structure Scope where
  owner : Nat
  project : Nat
  ticket : Nat
  role : Nat
  deriving DecidableEq

inductive Origin where
  | current | failed | ended | excluded
  deriving DecidableEq

structure Source where
  scope : Scope
  origin : Origin
  completed : Bool
  time : Nat
  id : Nat
  native : Bool
  harness : Nat
  provider : Nat

def compatible (v : Source) (h p : Nat) : Bool :=
  v.native && v.harness == h && v.provider == p

def current (s : Scope) (v : Source) : Bool :=
  decide (v.scope = s ∧ v.completed ∧ v.origin = .current)

def eligible (s : Scope) (h p : Nat) (v : Source) : Bool :=
  decide (v.scope = s ∧ v.completed ∧ (v.origin = .failed ∨ v.origin = .ended) ∧
    compatible v h p)

def selectStrict (xs : List Source) (s : Scope) (h p : Nat) : Option Source :=
  match xs.find? (current s) with
  | some v => if compatible v h p then some v else none
  | none => xs.find? (eligible s h p)

theorem bindingCurrent (xs : List Source) (s : Scope) (h p : Nat) (v : Source)
    (found : xs.find? (current s) = some v) :
    selectStrict xs s h p = if compatible v h p then some v else none := by
  simp [selectStrict, found]

theorem unusableCurrent (xs : List Source) (s : Scope) (h p : Nat) (v : Source)
    (found : xs.find? (current s) = some v) (bad : compatible v h p = false) :
    selectStrict xs s h p = none ∧ decideSession .resume .missing = .error := by
  simp [selectStrict, found, bad, decideSession]

theorem failedRunEligible (v : Source) (done : v.completed) (failed : v.origin = .failed)
    (saved : v.native) : eligible v.scope v.harness v.provider v := by
  simp [eligible, compatible, done, failed, saved]

theorem isolated (xs : List Source) (s : Scope) (h p : Nat) (v : Source)
    (found : selectStrict xs s h p = some v) :
    v.scope.owner = s.owner ∧ v.scope.project = s.project ∧ v.scope.ticket = s.ticket ∧
    v.scope.role = s.role ∧ v.completed ∧ v.native ∧ v.harness = h ∧ v.provider = p := by
  unfold selectStrict at found
  split at found
  next w hw =>
    have ok := List.find?_some hw
    split at found
    next good =>
      cases found
      simp [current] at ok
      simp [compatible] at good
      simp [ok.1, ok.2.1, good]
    next => contradiction
  next =>
    have ok := List.find?_some found
    simp [eligible, compatible] at ok
    simp [ok.1, ok.2.1, ok.2.2.2]

def newer (a b : Source) : Prop :=
  a.time > b.time ∨ (a.time = b.time ∧ a.id > b.id)

-- In the SQL order every other eligible row follows the unique first match.
theorem priorExists (xs : List Source) (s : Scope) (h p : Nat)
    (absent : xs.find? (current s) = none)
    (witness : ∃ w ∈ xs, eligible s h p w) :
    ∃ v, selectStrict xs s h p = some v := by
  simp only [selectStrict, absent]
  cases found : xs.find? (eligible s h p) with
  | none =>
    obtain ⟨w, mem, good⟩ := witness
    exact False.elim (List.find?_eq_none.mp found w mem good)
  | some v => exact ⟨v, rfl⟩

theorem latestPrior (xs : List Source) (s : Scope) (h p : Nat) (v : Source)
    (ordered : xs.Pairwise newer) (prior : v.origin ≠ .current)
    (found : selectStrict xs s h p = some v) :
    (∀ w ∈ xs, ¬ current s w) ∧ eligible s h p v ∧
    ∀ w ∈ xs, eligible s h p w → w = v ∨ newer v w := by
  unfold selectStrict at found
  split at found
  next w hw =>
    have ok := List.find?_some hw
    simp [current] at ok
    split at found
    next => cases found; exact False.elim (prior ok.2.2)
    next => contradiction
  next hn =>
    refine ⟨List.find?_eq_none.mp hn, List.find?_some found, ?_⟩
    obtain ⟨_, a, b, rfl, skip⟩ := List.find?_eq_some_iff_append.mp found
    intro w mem good
    rcases List.mem_append.mp mem with left | right
    · have bad := skip w left; simp [good] at bad
    · rcases List.mem_cons.mp right with eq | later
      · exact Or.inl eq
      · exact Or.inr ((List.pairwise_cons.mp (List.pairwise_append.mp ordered).2.1).1 w later)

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
  let scope : Scope := ⟨1, 1, 1, 1⟩
  let row := fun (id kind : Nat) (origin : Origin) =>
    Source.mk scope origin true 1 id (kind != 1) (if kind == 2 then 2 else 1)
      (if kind == 3 then 2 else 1)
  for now in [0, 1, 2, 3, 4] do
    for recent in [1, 2, 3, 4] do
      let foreign := { row 4 4 .ended with scope := ⟨2, 2, 2, 1⟩ }
      let prior := [foreign, row 3 recent .ended, row 2 4 .failed]
      let xs := prior ++ (if now == 0 then [] else [row 1 now .current])
      let selected := ((selectStrict xs scope 1 1).map Source.id).getD 0
      IO.println s!"strict {now} {recent} {selected}"
