# Testing Guide

Sacrum uses ExUnit with Ecto SQL Sandbox for isolated, concurrent database tests. All tests live under `test/` mirroring the `lib/` structure.

## Test Infrastructure

### Case Templates

| Module | Purpose | Key Imports |
|--------|---------|-------------|
| `Sacrum.DataCase` | Database/repo tests | `Ecto`, `Ecto.Changeset`, `Ecto.Query`, `errors_on/1` |
| `SacrumWeb.ConnCase` | HTTP/GraphQL tests | `Phoenix.ConnTest`, `Plug.Conn`, `create_user/1`, `authenticate/2` |

Both templates set up the Ecto SQL Sandbox automatically. Use `async: true` for parallel execution.

### External CLI Boundaries

Ordinary tests should exercise Sacrum modules and contracts directly, not a
globally installed CLI binary. Do not shell out to `vtb` from unit, contract, or
feature tests to prove behavior that lives in this repository.

If CLI parity matters, assert against shared in-repo code or a documented
contract instead of parsing `vtb --help` output or depending on whatever `vtb`
happens to be on `PATH`. Tests that intentionally validate an installed CLI
belong in an explicitly tagged integration suite.

### Helper Functions

**`SacrumWeb.ConnCase` provides:**

```elixir
# Create a test user with defaults
create_user()
create_user(%{email: "other@example.com", username: "other", password: "password123"})

# Add bearer token auth to a connection
authenticate(conn, user)
```

**`Sacrum.DataCase` provides:**

```elixir
# Convert changeset errors to a readable map
errors_on(changeset)
# => %{title: ["can't be blank"]}
```

### Common Setup Pattern

Most test modules define private setup helpers and use named setups:

```elixir
defmodule MyTest do
  use Sacrum.DataCase, async: true

  defp create_user(attrs \\ %{email: "test@example.com", username: "testuser", password: "password123"}) do
    {:ok, user} = Sacrum.Repo.Users.insert(attrs)
    user
  end

  defp create_project(user) do
    {:ok, project} = Sacrum.Repo.Projects.insert(user, %{name: "Test Project"})
    project
  end

  # Named setup for reuse across describe blocks
  defp setup_user_and_project(_context) do
    user = create_user()
    project = create_project(user)
    %{user: user, project: project}
  end

  describe "my feature" do
    setup [:setup_user_and_project]

    test "works", %{user: user, project: project} do
      # ...
    end
  end
end
```

## GraphQL Tests

GraphQL tests use `SacrumWeb.ConnCase` and POST queries to `/graphql`.

### Query Helper

Define a private helper in your test module:

```elixir
defp graphql(conn, query) do
  post(conn, "/graphql", %{"query" => query})
end
```

### Testing Queries

```elixir
describe "project queries" do
  setup [:setup_user_and_project]

  test "lists projects", %{conn: conn, user: user, project: project} do
    result =
      conn
      |> authenticate(user)
      |> graphql("{ projects { id name slug } }")
      |> json_response(200)

    assert [found] = result["data"]["projects"]
    assert found["id"] == project.id
  end

  test "gets a single project by id", %{conn: conn, user: user, project: project} do
    result =
      conn
      |> authenticate(user)
      |> graphql(~s|{ project(id: "#{project.id}") { id name } }|)
      |> json_response(200)

    assert result["data"]["project"]["id"] == project.id
  end
end
```

### Testing Mutations

```elixir
test "creates a task", %{conn: conn, user: user, project: project} do
  result =
    conn
    |> authenticate(user)
    |> graphql("""
      mutation {
        createTask(
          projectId: "#{project.id}"
          title: "New Task"
          description: "Task desc"
          level: "high"
          priority: "critical"
          tags: ["bug", "critical"]
        ) { id title description level priority tags }
      }
    """)
    |> json_response(200)

  data = result["data"]["createTask"]
  assert data["title"] == "New Task"
  assert data["tags"] == ["bug", "critical"]
end
```

### Testing GraphQL Errors

```elixir
test "returns error for nonexistent project", %{conn: conn, user: user} do
  fake_id = Ecto.UUID.generate()

  result =
    conn
    |> authenticate(user)
    |> graphql(~s|{ project(id: "#{fake_id}") { id } }|)
    |> json_response(200)

  assert result["data"]["project"] == nil
  assert [%{"message" => _}] = result["errors"]
end
```

### Testing Authentication

```elixir
test "rejects unauthenticated requests with 401", %{conn: conn} do
  conn = graphql(conn, "{ projects { id } }")
  assert conn.status == 401
end

test "rejects invalid token with 401", %{conn: conn} do
  conn =
    conn
    |> put_req_header("authorization", "Bearer sac_invalidtoken")
    |> graphql("{ projects { id } }")

  assert conn.status == 401
end
```

### Custom Scalar Gotchas

- **`:json` scalar** — Only accepts `String` input. In inline queries, use escaped JSON: `~S|{"key":"val"}|` inside `~s` strings. Variable-based queries with raw maps don't work because Absinthe parses them as input objects.
- **Type names in variable declarations** — Use Absinthe names: `Uuid4` (not `UUID4`), `Json` (not `JSON`), `Decimal` (not `DECIMAL`). Check with `Absinthe.Schema.lookup_type(Schema, :identifier).name`.
- **Decimal scalar** — Accepts string input like `"0.05"`.

## Repository Tests

Use `Sacrum.DataCase` for testing repo modules directly.

### Testing CRUD Operations

```elixir
describe "insert/2" do
  test "creates task with valid attrs" do
    user = create_user()
    project = create_project(user)

    {:ok, task} = Sacrum.Repo.Tasks.insert(project, %{title: "My Task", description: "A description"})

    assert task.title == "My Task"
    assert task.project_id == project.id
    refute Map.has_key?(task, :short_id)
  end

  test "rejects missing title" do
    user = create_user()
    project = create_project(user)

    {:error, changeset} = Sacrum.Repo.Tasks.insert(project, %{})
    assert %{title: ["can't be blank"]} = errors_on(changeset)
  end
end
```

### Testing Domain Validation Errors

```elixir
describe "add_dependency/2" do
  test "rejects self-dependency" do
    task = create_task(project, "A")
    assert {:error, :self_dependency} = TaskDependencies.add_dependency(task, task)
  end

  test "rejects circular dependency" do
    task_a = create_task(project, "A")
    task_b = create_task(project, "B")

    {:ok, _} = TaskDependencies.add_dependency(task_a, task_b)
    assert {:error, :circular_dependency} = TaskDependencies.add_dependency(task_b, task_a)
  end

  test "does not find another user's task" do
    task = create_task(project, "Task")
    foreign_task = create_task(foreign_project, "Foreign")

    assert {:error, :not_found} = TaskDependencies.add_dependency(task, foreign_task)
  end
end
```

## Channel Tests

Channel tests use `Sacrum.DataCase` with `Phoenix.ChannelTest` imported.

### Setup

```elixir
defmodule SacrumWeb.ProjectChannelTest do
  use Sacrum.DataCase, async: true
  import Phoenix.ChannelTest

  alias SacrumWeb.UserSocket

  @endpoint SacrumWeb.Endpoint

  defp setup_socket do
    {:ok, user} = Users.insert(%{email: "channel@example.com", username: "channeluser", password: "password123"})
    {:ok, token, _api_token} = Auth.create_api_token(user, %{name: "test token"})
    {:ok, project} = Projects.insert(user, %{name: "Test Project"})
    {:ok, socket} = connect(UserSocket, %{"token" => token})
    {user, project, socket}
  end
end
```

### Testing Channel Joins

```elixir
test "can join project channel for owned project" do
  {_user, project, socket} = setup_socket()
  assert {:ok, _reply, socket} = subscribe_and_join(socket, "project:#{project.id}")
  assert socket.assigns.project.id == project.id
end

test "cannot join another user's project" do
  {_user, _project, socket} = setup_socket()
  {:ok, other_user} = Users.insert(%{email: "other@example.com", username: "other", password: "password123"})
  {:ok, other_project} = Projects.insert(other_user, %{name: "Other Project"})

  assert {:error, %{reason: "not found"}} = subscribe_and_join(socket, "project:#{other_project.id}")
end
```

### Testing Execution Delivery

Execution commands use the authenticated `daemon:<daemon_id>` channel. See
`test/sacrum_web/channels/daemon_channel_test.exs` for socket authentication and
command delivery, and `test/sacrum/realtime/command_broadcaster_test.exs` for
payloads, target isolation, and the zero-query broadcast boundary. Project
channels continue to carry state updates, not execution commands.

### Testing Broadcasts from Repo Operations

```elixir
test "creating a task broadcasts task_created" do
  {_user, project} = setup_channel()

  {:ok, task} = Tasks.insert(project, %{title: "New Task"})

  assert_broadcast "task_created", payload
  assert payload.id == task.id
  assert payload.title == "New Task"
end

test "deleting a task broadcasts task_deleted" do
  {_user, project} = setup_channel()
  {:ok, task} = Tasks.insert(project, %{title: "To Delete"})
  assert_broadcast "task_created", _

  {:ok, _} = Tasks.delete(task)
  assert_broadcast "task_deleted", payload
  assert payload.id == task.id
  assert payload.schema_version == 1
  assert payload.current_step_id == task.current_step_id
end
```

### Build Helpers for Channel Test Data

Channel tests often need plain maps (not DB records) for broadcast payloads:

```elixir
defp build_task(project) do
  now = DateTime.utc_now()
  %{
    id: Ecto.UUID.generate(),
    title: "Test Task",
    project_id: project.id,
    inserted_at: now,
    updated_at: now
  }
end
```

## Socket Tests

```elixir
defmodule SacrumWeb.UserSocketTest do
  use Sacrum.DataCase, async: true

  test "connects successfully with valid API token" do
    {user, token} = create_user_and_token()
    assert {:ok, socket} = UserSocket.connect(%{"token" => token}, %Phoenix.Socket{}, %{})
    assert socket.assigns.current_user.id == user.id
  end

  test "rejects connection with invalid token" do
    assert :error = UserSocket.connect(%{"token" => "sac_invalid"}, %Phoenix.Socket{}, %{})
  end
end
```

## Running Tests

```bash
mix test                           # Run all tests
mix test test/path/to_test.exs     # Run specific file
mix test test/path:42              # Run specific test by line number
mix test --failed                  # Re-run previously failed tests
mix precommit                      # Full check: compile, deps, format, test
```

## Daemon enrollment validation

Use the assigned worktree's private test environment, never the task-management
control-plane connection. Set `SACRUM_TEST_ENV` to its private environment file path
before these commands. Export its assignments; sourcing plain assignments alone does
not make them visible to Mix. Do not print the file or environment values.

```bash
set -a
source "$SACRUM_TEST_ENV"
set +a
export POOL_SIZE=48
mix test test/sacrum/repo/schemas/daemon_credential_test.exs \
  test/sacrum/repo/schemas/daemon_test.exs \
  test/sacrum/repo/daemons_test.exs \
  test/sacrum/repo/daemon_exchange_test.exs \
  test/sacrum/repo/daemon_exchange_concurrency_test.exs \
  test/sacrum/accounts/daemons_test.exs \
  test/sacrum/daemon_provisioning_security_test.exs \
  test/sacrum_web/graphql/daemon_bootstrap_test.exs \
  test/sacrum_web/graphql/daemon_management_test.exs \
  test/sacrum_web/controllers/daemon_exchange_controller_test.exs \
  test/sacrum_web/channels/user_socket_test.exs \
  test/sacrum_web/channels/daemon_channel_test.exs \
  test/sacrum_web/daemon_operation_policy_test.exs \
  test/sacrum_web/daemon_enrollment_integration_test.exs
mix precommit
```

The larger pool avoids connection starvation when the private `DATABASE_URL`
overrides test configuration and the suite runs with 24 concurrent cases. The
race tests serialize their fixtures, use separate committed database sessions,
observe both contenders waiting on a held row lock, and clean up their records.
The lifecycle races (unregister/rotation/exchange) reuse the same barrier pattern;
a failure-injection trigger proves delete rollback and leaves both the daemon
and its cascaded credentials unchanged.
Other tests use the existing SQL sandbox.
`mix test` creates/migrates its configured
database; `mix precommit` also formats code and unlocks unused dependencies, so
review its diff before committing. Run full checks serially, not alongside another
full suite using the same worktree/build directory.

For application-restart acceptance, use the assigned private runtime, verify its
working directory and database, then run the documented protocol with disposable
fixtures. Keep generated credentials only in client memory, record booleans and
sanitized error codes, disconnect before restarting the owned app, reconnect with
the same daemon ID/credential, and delete the fixture owner afterward. This is a
separate runtime check; the normal suite does not restart the application or call
an installed external daemon CLI.

## First-step admission verification

Run `scripts/verify` from the checkout after `mix deps.get` with the same
logical-replication PostgreSQL setup as `mix test`. The Test job runs this
command on every PR to master. It uses npm exec to install everystate 0.4.1
on PATH for both the exhaustive check and ExUnit trace comparison. Local
verification used Node 26.2.0, npm 11.13.0, Elixir 1.20.4 and OTP 29.1.1.
Append the session tickets' pinned Lean proof and comparison commands to
this script so any failure stops the same job.

| Admission.tla action | Sacrum observation or operation |
| --- | --- |
| Manual | GraphQL runWorkflow and orchestrateTask call Scheduler.schedule_task/1 and Root.get_or_create/2. Repeating Manual represents retries. |
| Complete, Notify, Lose | A direct blocker's completed_at commits. Scheduler.notify_task_completed/2 may wake the dependent or the signal may be lost. |
| Crash, Restart, Recover | Loss of volatile owners, Scheduler.init/1 and the periodic handle_info(:recover_runs, state) scan through schedule_task_run/2. |
| Read, Dispatch | Eligibility is read before starting the FSM. ExecutionDispatcher.reserve/5 reconciles the locked run cursor and commit_visit/5 rechecks dependencies after locking the task. Competing attempts can adopt an existing execution. |

The bound is one absent or queued root or queued child, two interchangeable
direct blockers with monotonic completion, and one pending attempt per
source (manual, scan, notification). Attempts from the same source coalesce.
Restarts, scans and retries can repeat. The model counts durable first
executions. It abstracts away later workflow steps, changes to the dependency
graph, daemon delivery retries and resource allocation. Progress assumes
eventual scheduler stability and weak fairness of recovery and dispatch,
including available placement and capacity. A rejected manual request creates
no queue entry and has no recovery guarantee.

With Guard enabled the exhaustive check generated 192 states, 54 distinct,
depth 7. To reproduce the negative control without changing tracked files, run

```sh
cfg=$(mktemp)
sed 's/Guard = TRUE/Guard = FALSE/' formal/Admission.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/Admission.tla
```

Expect exit 12 and a Safe counterexample (23 generated, 17 distinct).
Manual creates a root and Dispatch records execution 1 with both blockers
still open. The public mutation test replays those starts and observes no
run, execution or daemon command. The restart test drives the scan explicitly
because test timers are disabled. The lost-notification test withholds the
final wakeup. The race test launches completion, retry and recovery concurrently
in the shared SQL sandbox. It allows up to four unobserved model actions
between snapshots for the completion and three contenders, whose order is
unknown. Other traces allow none. ExUnit compares database observations of
run kind, incomplete count and execution count with `everystate conform`,
and checks the actual run_step broadcast separately. These sampled traces
do not exhaust PostgreSQL interleavings.

For a CI failure drill in a disposable copy, disable Guard in Admission.cfg
and run `scripts/verify`. The counterexample must reach the log and the command
must exit 12. Disabling Recover instead breaks Progress (exit 13). Renaming
Manual throughout the model alone leaves the state search intact and must
fail ExUnit with the unmatched action.

## Session decisions

Install elan and run `scripts/verify` after the setup above. The command
installs the Lean 4 version pinned in `lean-toolchain` and runs both the
admission checks and `mix test formal/session_test.exs`. For the proofs and
reference output alone, run
`elan run --install "$(cat lean-toolchain)" lean -DwarningAsError=true --run formal/Session.lean`.
Warnings (including incomplete proofs), checker failures and differences in
the generated decisions fail verification.

The Lean proofs cover mode decisions and strict selection over ordered
source histories. They assume the adapter supplies execution order, prior
run classification, root-to-turn joins and normalized compatibility facts.
Twenty strict histories compare selected IDs against PostgreSQL with tied
timestamps, a foreign tenant, a failed run, missing IDs and harness/provider
mismatches. ExUnit compares all five modes over seven observations, then exercises
both destination and source roles over every subset of completed roles with
failed and unlinked history in PostgreSQL. Run
`mix test test/sacrum/orchestrator/resume_or_new_test.exs` for actual dispatch,
human input, wire commands, conversation roots and pinned retries.

## Disabled workspace reads

`scripts/verify` also checks `formal/WorkspaceRead.lean`. Its invariant is that
a request made while `:workspace_reads` is not `true` resolves to unavailable
with no database query or daemon registry lookup, and that the gate leaves
enabled requests unchanged. `ungatedViolates` is the negative control. The
bound is every combination of four facts: enabled, well-formed, owned and
online. The proof assumes the flag is read once per resolution. Later flag or
ownership changes are outside it and are caught by `WorkspaceReads.status/1`
before delivery and reply.

`mix test test/sacrum_web/channels/workspace_read_channel_test.exs` checks the
same rule in production with generated requests, Repo telemetry and call
tracing. Replay a failure with the printed `--seed`.

## Location exchange verification

For a non-nil `location_id`, `Repo.Daemons.exchange_bootstrap/3` either binds
its canonical UUID and issues one credential pair, or returns
`{:error, :invalid_credentials}` without changing enrollment rows. A rejected
ID leaves the bootstrap token usable. One account binds a location to at most
one daemon and another account can bind the same UUID independently.

`formal/LocationExchange.tla` checks this for one malformed and two valid
attempts on each of three daemons, two of which share an account, all using
one location. `scripts/verify` runs it (19311 states generated, 5535 distinct,
depth 15). It assumes a valid bootstrap proof, atomic PostgreSQL commits and
rollbacks, and no rotation, expiry, deletion or connection failure.

| Model constant | Implementation | FALSE violates |
| --- | --- | --- |
| Cast | `Ecto.UUID.cast/1` before enrollment writes | Typed: a malformed attempt raises |
| Locked | `FOR UPDATE` on the daemon row | Once: two retries both issue credentials |
| Unique | Unique index on `(user_id, location_id)` | OneOwner: two daemons bind one location |

Reproduce a negative control, expecting exit 12, with

```sh
cfg=$(mktemp)
sed 's/Cast = TRUE/Cast = FALSE/' formal/LocationExchange.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/LocationExchange.tla
```

The Cast counterexample is the malformed-location example in
`test/sacrum/repo/daemons_test.exs`. `location_exchange_property_test.exs`
compares generated histories, including rotation and repeated, foreign and
non-canonical IDs, with an independent model after every command.
`location_exchange_concurrency_test.exs` holds the daemon locks until all
contenders wait on them. Replay a property failure with the seed ExUnit prints.

## Capability name verification

A parsed capability group holds one entry per distinct trimmed, lowercase name,
with the readiness reported for it. Blank, overlong and colliding names reject
the whole report, so no merge can choose a readiness the daemon did not report
unambiguously.

`scripts/verify` proves this in `formal/CapabilityKeys.lean` for reports of any
size: `parseIff` characterizes acceptance, `noInventedCapability` traces each
stored value to a reported one and `orderIndependent` covers map order.
`lastWinsViolates` is the negative control: merging `Xcode: true` with
`xcode: false` yields either value depending on order. The proof treats the
normalization of one name as an arbitrary function. There is no concurrent
state, so there is no TLA+ model.

`daemon_report_test.exs` compares generated names with canonical names known by
construction. Replay a failure with the printed `--seed`.
`test/support/fixtures/capability_names.json` is language-neutral.
`reported` normalizes to `normalized`, or is rejected when that is null.
`requirements` states which placement requirements the result meets on macOS.
`location_admission_test.exs` runs it here. The Rust daemon's
`CapabilityReport::satisfies` must give the same answers.

Two names spelled identically in one JSON object collapse during JSON decoding
and cannot be detected here. Elixir and Rust lowercase a word-final Greek
capital sigma differently, so avoid it in capability names.
## Artifact revision verification

Every accepted artifact write keeps its bytes, producer and number forever, the
artifact row is always the last accepted write, and an execution contributes at
most one revision per artifact.

`formal/ArtifactRevisions.tla` checks this for one pre-existing artifact, one
execution delivered twice, a competing execution and one edit without a known
producer. `scripts/verify` runs it (153 states generated, 129 distinct, depth
9). It assumes atomic PostgreSQL commits. It leaves out creation of the first
revision, rollback, deletion and attachments.

| Model constant | Implementation | FALSE violates |
| --- | --- | --- |
| Locked | `Repo.Artifacts.update/3` reloads the row `FOR UPDATE` | Preserved: two writers replace one version and a write is lost |
| Archive | Insert into `artifact_revisions` in the same transaction | Preserved: the replaced version is gone |
| Dedupe | Producer check on the current and archived versions, backed by a unique index | Once: a replay adds a second revision |

Reproduce a negative control, expecting exit 12, with

```sh
cfg=$(mktemp)
sed 's/Locked = TRUE/Locked = FALSE/' formal/ArtifactRevisions.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/ArtifactRevisions.tla
```

`artifact_revisions_property_test.exs` compares generated histories with an
independent model after every command, covering arbitrary workflow and logical
names, replays, rollbacks, unpersisted outputs and another account.
`artifact_revisions_concurrency_test.exs` races first writes and the Locked
counterexample, releasing the contended row only once every writer waits on it.

## Checkout inventory verification

Within one account and location, the discovered projects equal the newest
accepted complete snapshot plus every accepted partial sent after it. Arrival
order and repetition do not matter. Only an owner changes execution policy.

`formal/CheckoutInventory.tla` checks both rules. The bound is two projects,
three snapshots and two generations, with disconnects, owner decisions and any
sent snapshot arriving late, repeatedly or never. `scripts/verify` runs it
(352881 states generated, 129327 distinct, depth 12). It assumes atomic
PostgreSQL commits and omits readiness, origin matching, project deletion and
credential changes.

| Model constant | Implementation | FALSE violates |
| --- | --- | --- |
| Ordered | Generation match and increasing sequence under `FOR UPDATE` | Converges: a delayed snapshot overwrites a newer one |
| Merge | Only complete snapshots delete unlisted `project_checkouts` | Converges: a partial erases an unrelated project |
| Keep | Discovery never writes `project_locations` | OwnerDecides: rediscovery changes the policy |

Reproduce a negative control, expecting exit 12, with

```sh
cfg=$(mktemp)
sed 's/Ordered = TRUE/Ordered = FALSE/' formal/CheckoutInventory.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/CheckoutInventory.tla
```

`checkout_inventory_property_test.exs` compares production with an oracle over
generated histories, adding readiness, foreign project IDs and a second account
that binds the same location UUID. `checkout_inventory_concurrency_test.exs`
holds the inventory row until all contenders wait on it.
`checkout_inventory_channel_test.exs` replays the counterexamples over the
daemon channel with a real disconnect and reconnect.
`repository_origin_test.exs` generates remotes from a known identity, so its
oracle never parses. Origin rules are pure string validation and have no formal
model. Replay a property failure with the seed ExUnit prints.

## Placement contract verification

Repository observations follow the inventory rules above: they equal the newest
accepted complete version 2 snapshot plus every later partial. Version 1
snapshots never change them. A policy never references a repository that was
deleted or belongs to another project.

`formal/CheckoutInventory.tla` already covers the snapshot rule, because both
versions advance one generation and sequence under the same row lock. Policies
and version ranges are validated values without concurrent state, so they have
no model.

`placement_contract_test.exs` replays the fixtures shared with the clients over
GraphQL and the daemon channel. `project_repositories_property_test.exs` compares
delayed and repeated snapshots with an oracle that works from send order, and
checks merging and version order. `project_repositories_concurrency_test.exs`
races deletion against a policy that requires the repository. Replay a property
failure with the printed `--seed`.

`policy_admission_test.exs` runs a full Mac and a partial Linux machine from preview to
delivery and compares generated fleets with an oracle. Policy checks read snapshots and
add no concurrent state, so they have no model.

`execution_path_test.exs` compares the path rules with a walk over every simple path of
small generated graphs. `execution_compatibility_test.exs` covers the provider and
harness comparison from selection to delivery. The comparison reads a snapshot and adds
no concurrent state, so it has no model.

## Project location batch verification

`Project.locations` returns exactly the caller's memberships of that project,
ordered by location. Resolving it for any number of projects adds at most one
membership query. Other accounts' rows are never returned.

`scripts/verify` proves in `formal/ProjectLocations.lean`, for any rows and
requested projects, that an account-scoped batch grouped by project equals the
individual read, including order. `unscopedViolates` is the negative control:
without the account filter, a loaded foreign project returns its rows. The proof
assumes both reads see the same snapshot and that Dataloader groups rows by
project. The read has no concurrent protocol, so there is no TLA+ model.

`project_locations_batch_test.exs` checks both assumptions against PostgreSQL
with generated overlapping memberships for two accounts that bind the same
location UUIDs: up to six projects, four locations and six owner decisions per
project. Its oracle records owner decisions and never reads memberships back.
Replay a failure with the printed `--seed`.

Batched fields resolve after every root field. In a document with several
mutations, `locations` therefore reflects all of them.

## Run artifact link batch verification

`TaskRun.artifactLinks` returns exactly the caller's links in the run's project
whose subject is the run or any of its executions, newest first with link ID as
the tie-breaker. Resolving it for any number of runs adds at most one link
query. Links of the ticket, another project or another account are never
returned.

`scripts/verify` proves in `formal/RunArtifactLinks.lean`, for any links,
executions and requested runs, that the batch grouped by run equals the
individual read, including order. `unscopedViolates` is the negative control:
without the project match, another project's link is returned. The proof assumes
unique run and execution IDs and one snapshot for both reads. The read has no
concurrent protocol, so there is no TLA+ model.

`run_artifact_links_batch_test.exs` checks the rule against PostgreSQL. The
generated bound is five runs of three executions, five links per run with
colliding times, and three shared artifacts that are rewritten afterwards. Its
oracle records links as they are written and never reads them back. Examples
cover query counts for one and eight runs, history pages, several projects,
original artifact revisions and account isolation. Replay a failure with the
printed `--seed`.

Like `Project.locations`, the field resolves after every root field.

## Resource reservation verification

A grant or dispatch never leaves a location's reservations above its current
budget, and reservations always equal the sum held by live owners, however often
one is released.

`formal/Reservations.tla` checks this for three requests of sizes 2, 2 and 1
against budgets of 0 (expired) to 4, with reports, expiry, cancellation and one
repeated release in any order. `scripts/verify` runs it (4771 states generated,
585 distinct, depth 9). It covers one resource on one location and one pool
process. Bounded waiting is not promised or checked.

| Model constant | Implementation | FALSE violates |
| --- | --- | --- |
| Atomic | `ExecutionPool.Core` checks and charges in one transition | WithinBudget: the budget changes between check and grant |
| Once | `Core.release_slot/2` ignores a slot that is not held | Ledger: a repeated release returns the amount twice |
| Recheck | `ExecutionDispatcher.reserve/5` checks the ledger again | WithinBudget: work dispatches after its budget expired |

Reproduce a negative control, expecting exit 12, with

```sh
cfg=$(mktemp)
sed 's/Atomic = TRUE/Atomic = FALSE/' formal/Reservations.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/Reservations.tla
```

`execution_pool_model_test.exs` runs generated requests, reports, expiries,
releases and owner deaths against the pure core and the server, comparing both
with a ledger recomputed from live owners. `resource_admission_test.exs`
compares ranking with an oracle over generated fleets: disconnected and stale
daemons, missing Git, Linux against Xcode, saturation, budgets and pins. It also
replays the Once and Recheck counterexamples through real dispatch. Ranking is a
pure rule over those facts and has no formal model. Replay a property failure
with the seed ExUnit prints.

## Run history and evidence verification

One pass over a history returns no row twice and every row that existed when it
began, whatever is inserted or changed meanwhile. A reload with no later writes
matches the stored rows. Evidence of an execution never depends on the current
workflow, checkout or artifact.

`formal/RunHistory.tla` checks the paging rules. The bound is two to four rows,
pages of one row, three writes and two passes, with inserts, changes, lost
responses and a reconnect in any order. `scripts/verify` runs it (7352 states
generated, 4229 distinct, depth 10). It assumes rows commit in key order. One
that commits late, or on a node with a slower clock, may be absent from a pass
in progress and appears on the next reload.

| Model constant | Implementation | FALSE violates |
| --- | --- | --- |
| Immutable | Order by `(inserted_at, id)`, not `updated_at` | Complete: a changed run jumps above the cursor and is missed |
| Keyset | The cursor holds the last row's key, not an offset | Once: an insert shifts rows and one is returned twice |

Reproduce a negative control, expecting exit 12, with

```sh
cfg=$(mktemp)
sed 's/Immutable = TRUE/Immutable = FALSE/' formal/RunHistory.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/RunHistory.tla
```

`run_history_property_test.exs` pages through GraphQL during generated writes,
with colliding insertion times, and compares the result with the list of
writes. It also compares attempt numbers with a fold over each run, before and
after a step is deleted. `run_evidence_test.exs` drives real dispatch, retry,
routing and artifact persistence, then changes the workflow, checkout and
artifact between two pages. `redaction_test.exs` generates credentials apart
from the text around them, so its oracle never parses. Evidence and redaction
are pure functions of stored rows and have no formal model. Replay a property
failure with the seed ExUnit prints.

## Observer absence verification

Six sibling tickets, 1, 2 and 5 on one location with two slots and 3, 4 and 6
on another with one, each complete once on their own location whether or not a
client is watching. No location exceeds its limit. An observer that rejoins and
reloads run history holds the server's state for every ticket.

`formal/ObserverAbsence.tla` checks this for those tickets and limits, with the
observer leaving, rejoining or staying away in any order. `scripts/verify` runs
it (107891 states generated, 22498 distinct, depth 14). It assumes connected
daemons that eventually finish their work and changes delivered in commit order
to a joined observer. It leaves out projection delay and slots during recovery.

| Model constant | Implementation | FALSE violates |
| --- | --- | --- |
| Detached | Orchestration never reads channel presence | Progress: work stops while the observer is away (exit 13) |
| Capped | `ExecutionPool` and `LocationAdmission` check the daemon limit | WithinCapacity: a location runs too many tickets |
| Adopt | `ExecutionDispatcher.reserve/5` replays the current execution | Once: a restarted owner dispatches a second execution |
| Refetch | The client reloads `projectRunHistory` after joining | Reconciled: changes made during the absence stay missing |

Reproduce a negative control, expecting exit 12 unless noted, with

```sh
cfg=$(mktemp)
sed 's/Refetch = TRUE/Refetch = FALSE/' formal/ObserverAbsence.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/ObserverAbsence.tla
```

`observer_absence_test.exs` runs the same scenario through real orchestration.
`Sacrum.Peers` gives each daemon and the observer its own credential, used for
both its socket and its GraphQL requests. Writes commit on a connection without
a sandbox transaction, so the observer receives projections of the real WAL.
The generated test mixes completions, acceptances, absences, daemon reconnects
and recovery scans. After each command it compares the running tickets with the
slot model and, while joined, the observer's view with the commands sent. It
finally compares owners, executions and outputs with what the daemons reported.
Another test covers an offline pin and an Xcode request on Linux, alone and
beside a runnable sibling. Replay a failure with the printed `--seed`.

Peers use the Phoenix test transport, so WebSocket framing, a native daemon and
the GUI are not exercised here. If an owner process dies, its slot is released
while the daemon keeps working, so the location can briefly exceed its limit.
The scenario kills an owner only when no other ticket waits for its slot.

## Default ticket placement

`default_ticket_placement_test.exs` removes the setting and runs a Mac epic with
a ticket pinned to Omarchy, its nested child and two Mac siblings under one limit.
It also replays a command after a daemon reconnect and worker restart, and keeps a
tree created with `false` on its root through an upgrade. Tests of root affinity
set it explicitly.

## Dependent ticket placement

`dependent_ticket_placement_test.exs` is the release gate for distributed tickets. It runs
A → B beside an independent C on two machines and covers unpublished work, published
commits, artifacts, control-only dependencies, fan-in, disconnects, worker restarts, a
daemon without revision reports and rollback. It also asserts that daemons receive nothing
but `run_step`.

`dependency_access_test.exs` compares generated sets of inputs with an oracle in preview,
selection and admission, with and without `requireCapabilities`. It also replays generated
attempts, including failed deliveries, and expects the last accepted one to locate the
work. The check reads snapshots
and is repeated before each delivery, so it has no model.

## Dependencies between projects

`cross_project_dependencies_test.exs` runs a ticket whose blockers are in another project:
fan-in, a lost completion signal, idle dependents, archived, deleted and reopened blockers,
and declared inputs. `task_dependencies_test.exs` compares generated edges over three
projects with `:digraph`. `task_dependency_concurrency_test.exs` closes a cycle through
each entry point while the first edge is uncommitted and observes the contender waiting.
`formal/Admission.tla` has no projects. Its guard reads blockers by task, so it covers these
edges, but its `Notify` action also starts idle dependents, which only happens within one
project.

## Upgrade and downgrade rehearsal

Invariant: a downgrade proceeds only when no distributed tree is active, and an
upgrade or permitted rollback changes no value in a column that both schemas
have. A refused rollback changes neither rows nor schema.

`formal/PlacementDowngrade.tla` checks the procedure for two workers that start
with either setting, two consecutive trees of one root and one child, and
admissions that read the setting before they commit. `scripts/verify` runs it
(570 states generated, 205 distinct, depth 13). It assumes nobody enables the
setting again after disabling it and that active runs eventually finish.

| Model constant | Implementation | FALSE violates Recoverable |
| --- | --- | --- |
| Everywhere | The operator runs the check on every worker | An unchecked worker admits a tree after the other passed |
| Restart | Disabling restarts the worker | An admission that read the old setting commits after the checks |
| Descendants | `check_placement_downgrade/0` joins each run to its root | A stopped root hides its active child |

Reproduce a negative control, expecting exit 12, with

```sh
cfg=$(mktemp)
sed 's/Descendants = TRUE/Descendants = FALSE/' formal/PlacementDowngrade.cfg > "$cfg"
npx --yes everystate@0.4.1 -json -config "$cfg" formal/PlacementDowngrade.tla
```

`placement_downgrade_property_test.exs` runs generated admissions, children,
stops and restarts against the real check and compares each answer with a list
of the trees. Joining a run to itself instead of its root shrinks to
`[{:root, :b, :stopped}, {:child, 0, :queued}]`, the Descendants trace.

`scripts/rehearse` creates a database, runs `rehearsal/upgrade_test.exs` and
drops it. `scripts/verify` includes it. Set `REHEARSAL_SERVER` to use another
server and pass `--seed` to replay a failure. The scenario

1. completes a ticket and leaves a legacy tree running, with one command
   accepted and one not, then removes the location schema to obtain a populated
   older database
2. upgrades and compares every row, then resumes the tree under its old daemon
   credential and execution IDs
3. starts a distributed tree on two locations and expects a rollback to be
   refused while the setting is on, while both tickets run and while one runs
4. drains it, retries the rollback with the legacy tree still running, compares
   every remaining column, upgrades again and finishes the legacy tree

A property repeats the rollback and upgrade over generated run statuses,
lineages and artifact edits.

`scripts/rehearse-previous` needs full Git history, so CI does not run it. It
builds `ce855b3`, the last release without tree policy, and hands it a database
with a legacy, a drained and an active distributed tree on the current schema.
That release finishes the legacy tree and leaves the drained tree's runs,
executions, artifacts and credentials identical. It rejects the active ticket
with `child_daemon_conflict` and leaves the run executing after its result
arrives. The current release then finishes it without a second execution.

The older database in step 1 comes from reversing the migrations rather than
from an older release. Peers use the Phoenix test transport. Not covered are
production data volumes, lock times, native daemons, the GUI and workers of both
releases running at once.
