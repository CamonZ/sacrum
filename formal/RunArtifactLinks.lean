inductive Subject where
  | run (id : Nat)
  | execution (id : Nat)
  | ticket (id : Nat)
  deriving DecidableEq

structure Run where
  id : Nat
  user : Nat
  project : Nat
  deriving DecidableEq

structure Execution where
  id : Nat
  run : Nat
  user : Nat
  project : Nat
  deriving DecidableEq

structure Link where
  id : Nat
  user : Nat
  project : Nat
  subject : Subject
  deriving DecidableEq

def attached (executions : List Execution) (user project run : Nat) (link : Link) : Bool :=
  link.user == user && link.project == project &&
    match link.subject with
    | .run id => id == run
    | .execution id => executions.any fun e =>
        e.id == id && e.run == run && e.user == user && e.project == project
    | .ticket _ => false

def individual (links : List Link) (executions : List Execution) (user project run : Nat) :
    List Link :=
  links.filter (attached executions user project run)

-- One row per link and requested run it belongs to, in link order.
def batch (links : List Link) (executions : List Execution) (runs : List Run) (user : Nat)
    (requested : List Nat) : List (Nat × Link) :=
  links.flatMap fun link =>
    (runs.filter fun r =>
      r.user == user && requested.contains r.id && attached executions user r.project r.id link)
      |>.map fun r => (r.id, link)

def group (rows : List (Nat × Link)) (run : Nat) : List Link :=
  (rows.filter fun row => row.1 == run).map Prod.snd

theorem groupOfOneLink (runs : List Run) (keep : Run → Bool) (link : Link) (run : Run)
    (unique : runs.Pairwise fun a b => a.id ≠ b.id) (stored : run ∈ runs) :
    group ((runs.filter keep).map fun r => (r.id, link)) run.id =
      if keep run then [link] else [] := by
  have absent : ∀ rest : List Run, (∀ r ∈ rest, r.id ≠ run.id) →
      group ((rest.filter keep).map fun r => (r.id, link)) run.id = [] := by
    intro rest other
    simp only [group, List.map_eq_nil_iff, List.filter_eq_nil_iff, List.mem_map, List.mem_filter]
    rintro _ ⟨r, ⟨member, _⟩, rfl⟩
    simpa using other r member
  induction runs with
  | nil => cases stored
  | cons head tail ih =>
    rw [List.pairwise_cons] at unique
    rcases List.mem_cons.mp stored with rfl | later
    · have rest := absent tail fun r member => (unique.1 r member).symm
      unfold group at rest ⊢
      by_cases kept : keep run <;> simp_all <;> exact rest
    · have rest := ih unique.2 later
      have differs := unique.1 run later
      unfold group at rest ⊢
      by_cases kept : keep head <;> simp_all

-- List equality covers order as well as contents.
theorem batchEqualsIndividual (links : List Link) (executions : List Execution) (runs : List Run)
    (requested : List Nat) (run : Run) (unique : runs.Pairwise fun a b => a.id ≠ b.id)
    (stored : run ∈ runs) (wanted : run.id ∈ requested) :
    group (batch links executions runs run.user requested) run.id =
      individual links executions run.user run.project run.id := by
  induction links with
  | nil => rfl
  | cons link rest ih =>
    have split : ∀ a b, group (a ++ b) run.id = group a run.id ++ group b run.id := by
      simp [group]
    simp only [batch, List.flatMap_cons] at ih ⊢
    rw [split, ih, groupOfOneLink _ _ _ _ unique stored]
    by_cases own : attached executions run.user run.project run.id link <;>
      simp [individual, wanted, own]

theorem batchExcludesOtherAccounts (links : List Link) (executions : List Execution)
    (runs : List Run) (user : Nat) (requested : List Nat) :
    ∀ row ∈ batch links executions runs user requested, row.2.user = user := by
  intro row member
  simp only [batch, List.mem_flatMap, List.mem_map, List.mem_filter, attached] at member
  grind

theorem batchExcludesTickets (links : List Link) (executions : List Execution)
    (runs : List Run) (user : Nat) (requested : List Nat) :
    ∀ row ∈ batch links executions runs user requested, ∀ id, row.2.subject ≠ .ticket id := by
  intro row member
  simp only [batch, List.mem_flatMap, List.mem_map, List.mem_filter, attached] at member
  grind

def ignoringProject (links : List Link) (user run : Nat) : List Link :=
  links.filter fun link => link.user == user && link.subject == .run run

-- Negative control: without the project match a link from another project is returned.
theorem unscopedViolates :
    ∃ links user project run,
      ignoringProject links user run ≠ individual links [] user project run :=
  ⟨[⟨1, 1, 2, .run 1⟩], 1, 1, 1, by decide⟩
