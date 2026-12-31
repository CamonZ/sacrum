structure Row where
  user : Nat
  project : Nat
  location : Nat
  deriving DecidableEq

def individual (rows : List Row) (user project : Nat) : List Row :=
  rows.filter fun row => row.user == user && row.project == project

def scopedBatch (rows : List Row) (user : Nat) (projects : List Nat) : List Row :=
  rows.filter fun row => row.user == user && projects.contains row.project

def unscopedBatch (rows : List Row) (projects : List Nat) : List Row :=
  rows.filter fun row => projects.contains row.project

def group (rows : List Row) (project : Nat) : List Row :=
  rows.filter fun row => row.project == project

-- List equality covers order as well as contents.
theorem batchEqualsIndividual (rows : List Row) (user project : Nat) (projects : List Nat)
    (requested : project ∈ projects) :
    group (scopedBatch rows user projects) project = individual rows user project := by
  simp only [group, scopedBatch, individual, List.filter_filter]
  apply List.filter_congr
  intro row _
  grind

theorem batchExcludesOtherAccounts (rows : List Row) (user : Nat) (projects : List Nat) :
    ∀ row ∈ scopedBatch rows user projects, row.user = user := by
  intro row member
  simp [scopedBatch] at member
  exact member.2.1

-- Negative control: without the account filter a requested project leaks its rows.
theorem unscopedViolates :
    ∃ rows user projects project, project ∈ projects ∧
      group (unscopedBatch rows projects) project ≠ individual rows user project :=
  ⟨[⟨2, 1, 1⟩], 1, [1], 1, by decide⟩
