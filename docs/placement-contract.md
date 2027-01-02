# Placement Contract

How a project says what its work needs, and how machines say what they have.
The two never mix. Owners write policy over GraphQL. Daemons report observations
that expire, and no observation changes a policy.

A project enforces its policy only while `requireCapabilities` is true. See
[How a policy is enforced](#how-a-policy-is-enforced).
[Inference evidence](#inference-evidence) does not depend on that flag: a daemon that
reports it only receives steps it can launch. [Dependency inputs](#dependency-inputs)
do not depend on it either.

| Value | Written by | Read from |
| --- | --- | --- |
| Declared repositories | Owner: `createProjectRepository`, `updateProjectRepository`, `deleteProjectRepository` | `project.repositories` |
| Project defaults | Owner: `setProjectPlacementPolicy` | `project.placementPolicy` |
| Ticket additions | Owner: `setTaskPlacementAdditions` | `task.placementAdditions`, `task.effectivePlacementPolicy` |
| Repository observations | Daemon: `checkout_inventory` version 2 | `project.repositories.locations` |
| Tool and service observations | Daemon: `evidence` in `report` or `heartbeat` | `daemon.capabilityEvidence` |
| What a dependency needs | Owner: `setTaskDependencyInput` | `task.dependencyInputs` |
| Published commits | Owner: `setTaskPublishedRevisions` | `task.publishedRevisions`, `project.requiredRevisions` |
| Readable commits | Daemon: `revisions` in `report` or `heartbeat` | `placementDecisions`, `admissionDiagnosis` |
| Launchable provider and harness pairs | Daemon: `inference` in `report` or `heartbeat` | `daemon.inferenceEvidence`, `blockingSteps` |

Everything is scoped to the caller's account. Rows of another account look the
same as missing ones. As with every mutation, a daemon access token acts with the
GraphQL rights of its account.

## Repositories

A declared repository has a stable `id`, a `name` and an `origin`. The ID survives
renames and a changed origin, so policies keep pointing at it. Names use letters,
digits, dots, dashes and underscores, and are not paths. Origins follow the
[matching rules](daemon-lifecycle.md#origin-matching). Names and origins are unique
within a project, which can declare up to 100 repositories.

Changing an origin discards what machines reported for the old one. A repository
that the project policy or any ticket requires cannot be deleted.

`project.origin`, `project.locations` and `project.availability` describe the
project's own checkout and are unchanged.

## Policy

Defaults and additions share one shape. Setting replaces the whole document and
null clears it.

```json
{
  "version": 1,
  "repositoryIds": ["0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9a01"],
  "requirements": [
    {"anyOf": [{"kind": "TOOL", "name": "rust", "minimumVersion": "1.85", "belowVersion": "2"}]},
    {"anyOf": [{"kind": "SERVICE", "name": "docker"}, {"kind": "SERVICE", "name": "podman"}]}
  ],
  "resources": [{"name": "memory_mib", "amount": 8192}]
}
```

- `repositoryIds` is the explicit set that must be checked out. Undeclared IDs and
  those of other projects are rejected. A repository that is declared but not listed is
  not required.
- Every entry in `requirements` must hold, through any one of its alternatives.
  There are up to 32 requirements of 1 to 8 alternatives.
- `kind` is `OS`, `TOOL`, `SERVICE`, `PROVIDER` or `HARNESS`. Names are trimmed and
  lowercased, up to 64 letters, digits, dots, dashes, underscores and plus signs.
- Versions have one to four numeric components, and missing ones count as zero.
  The minimum is inclusive and the upper bound exclusive. Empty and reversed ranges
  are rejected. Only tools and services take versions.
- `resources` uses the names and units of
  [resource requests](client-taskrun-contract.md#resource-requests), at most once each. Names,
  including the accelerator kind, follow the capability name rules.

Paths, shell commands and recognizable credentials are rejected as names, and there
is no field for a probe. A policy names a capability. How to check it is decided on
the machine.

`effectivePlacementPolicy` contains every repository and requirement of both parts
and the larger amount of each resource, so a ticket cannot weaken its project.
`placementRequirements` is separate and keeps working as before. Additions cannot
change while the ticket has an active run (`workspace_locked`).

### How a policy is enforced

With `requireCapabilities`, a machine must meet the whole `effectivePlacementPolicy` in
addition to the checks in [Enforcement flags](#enforcement-flags).

| Need | Met by |
| --- | --- |
| Repository | A `READY` observation at the machine's location. The project's own checkout is still required too |
| `OS` | The reported `os`, compared exactly |
| `TOOL`, `SERVICE` | A ready, unexpired entry in [capability evidence](#capability-evidence) within the version range. An entry for this project replaces the machine-wide one. `capabilities.tools` does not count |
| `PROVIDER`, `HARNESS` | True in `capabilities.providers` or `capabilities.harnesses`, under the names used there |
| Resource | The larger of the policy's amount and the one in `placementRequirements`, reserved with the slot |

`placementDecisions`, admission, dispatch and delivery use the same check. A machine that
lacks repositories or capabilities has the reason `placement_policy_unmet`, and `unmet`
says what was found:

```text
repository:trade_gateway (absent)
tool:rust >=1.85 <2 (found 1.79.0)
service:docker (unavailable) or service:podman (missing)
```

These strings are display text. Resources keep the reasons `resources_unknown` and
`insufficient_resources`.

Among eligible machines, those that can launch more of the remaining steps come first, then
those with fewer occupied slots, then the lower daemon ID. A pin or an assigned workspace
leaves one candidate, and the work waits for it.

An assigned run waits on its machine while the policy is unmet and continues once it is
met, as for `missing_execution_profile`. Accepted work is not interrupted. A changed
project policy applies from the next check, and changed amounts are reserved with the next
slot.

## Repository inventory

`inventory_open` replies with `"versions": [1, 2]`. If the field is missing, the
server accepts only version 1. Version 2 of `checkout_inventory` adds two fields to
[version 1](daemon-lifecycle.md#checkout-inventories) and shares its generation,
sequence and retry rules.

```json
{
  "version": 2,
  "generation": "256ce807-993e-4eab-a8af-6491226901f3",
  "sequence": 1,
  "complete": true,
  "ttl_seconds": 300,
  "checkouts": [],
  "repositories": [
    {
      "repository_id": "0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9a01",
      "origin": "git@example.com:team/market_processor.git",
      "ready": true,
      "revision": "0123456789abcdef0123456789abcdef01234567"
    }
  ]
}
```

Read the declared repositories with the daemon's access token and report each one
found, with the origin of the actual checkout. `ready` is true, false, or null when
the daemon could not decide. A ready checkout needs its full commit ID. List up to
500 repositories, each once.

`complete` covers both lists, so a complete snapshot must also repeat every project
in `checkouts`. The reply adds `repository_ids`, all repositories now known at the
location. `unknown_repository` lists IDs that are undeclared, foreign or declared
with another origin. Fetch the declarations again and resend. Any other field,
such as a local path, rejects the snapshot.

| `discovery` | Meaning |
| --- | --- |
| `PRESENT` | An accepted snapshot listed it |
| `ABSENT` | The last complete version 2 snapshot omitted it and has not expired |
| `UNKNOWN` | Anything else |

`readiness` is `READY`, `NOT_READY`, `UNKNOWN`, or `STALE` once `expiresAt` passes.
Expiry is `ttl_seconds` (1 to 300) after receipt, on the server clock. Lower it by
the age of a cached result. Resending a snapshot does not extend it.

## Capability evidence

```json
{
  "version": 1,
  "evidence": {
    "version": 1,
    "ttl_seconds": 90,
    "entries": [
      {"kind": "tool", "name": "docker", "status": "ready", "version": "27.3.1"},
      {"kind": "service", "name": "docker", "status": "unavailable"},
      {"kind": "tool", "name": "rust", "status": "ready", "version": "1.79.0",
       "project_id": "417cc959-76bc-4918-b9e3-892530a4ecc5"}
    ]
  }
}
```

- `status` is `ready`, `unavailable` or `unknown`. Ready means a probe confirmed that it
  works. An installed Docker client whose socket is denied is a ready tool and an
  unavailable service.
- Leave `version` out when it is unknown or not numeric, as for a pre-release. Evidence
  without a version cannot meet a version range.
- `project_id` marks an observation that holds only inside that project, such as a
  toolchain override. It must belong to the daemon's account, otherwise the whole
  message is rejected with `unknown_project` and the offending `project_ids`.
- Each object replaces the previous one. A message without it keeps the previous one
  until it expires, `ttl_seconds` (1 to 300) after receipt. Then every status reads
  `STALE`. Disconnecting discards it.
- There are up to 128 entries within the 32 KiB report limit. Repeated entries and
  unknown fields reject the message. Never send paths, commands or probe output.

An accepted message with evidence is acknowledged with `"evidence_version": 1`. An
older server ignores the object and omits that field.

Evidence does not affect `health`, so an unavailable service does not stop a machine
from taking unrelated work. `capabilities` keeps its meaning and is still required for
admission.

## Inference evidence

States which provider and harness pairs the daemon can launch right now.

```json
{
  "version": 1,
  "inference": {
    "version": 1,
    "ttl_seconds": 90,
    "entries": [
      {"provider": "anthropic", "harness": "claude", "status": "ready",
       "operations": ["llm_inference", "structured_inference"]},
      {"provider": "antigravity_wf", "harness": "acp", "status": "ready",
       "operations": ["llm_inference"], "models": ["gemini-pro"]}
    ]
  }
}
```

- `harness` is `claude`, `codex`, `acp` or `typesafe`, as on a workflow step. The
  `claude_code` name of `capabilities.harnesses` is not accepted here.
- `provider` is the built-in name (`anthropic`, `openai`, `typesafe`) or the name of a
  local profile, trimmed and lowercased. Report every name under which a step may ask
  for it. Sacrum matches names exactly and knows no aliases.
- `ready` means that a launch through this pair would find its executable, profile and
  credentials. Use the same resolution as the launch itself.
- `operations` lists the step types it supports, at least one.
- `models` lists the only models it accepts. Leave it out when the daemon does not
  restrict them. An empty list, URLs, absolute paths and recognizable credentials are
  rejected.
- Expiry, replacement and disconnects work as for capability evidence. There are up to
  64 entries, one per pair, with up to 64 models each. An empty list of entries means
  that nothing can be launched.

An accepted message with `inference` is acknowledged with `"inference_version": 1`. An
older server ignores it and omits that field. Add `"inference_version": 1` to the join
parameters of `daemon:<daemon_id>` as well. Otherwise the daemon counts as an
older one between its join and its first report.

### What a step needs

| Part | Value |
| --- | --- |
| Harness | The step's harness |
| Provider | The configured provider, or the harness's built-in one. ACP has none, so an ACP step without a provider fits no reporting daemon |
| Model | The explicit model. Without one the daemon applies its default and no model is checked. A `codex_model_provider` override also skips the model check |

Only `llm_inference` and `structured_inference` steps are compared.

### Which steps are checked

Before a machine is assigned, Sacrum follows the current workflow definitions from the
task's current step to the end of the run, through routes, loops and transitions to
other workflows. At a `wait_children` step it includes the incomplete descendants that
share the workspace. Tickets that choose their own machine in a distributed tree are
left out.

- A machine fits when it can run at least one complete path. A step on every path is
  mandatory, wherever it is. A branch that may never be taken excludes nobody.
- Machines that cover every branch come first, then those that cover some, then older
  daemons.
- A loop without an exit must fit completely.
- What lies behind a target that cannot be resolved is unknown. It is checked once the
  run gets there.
- A `stop` step ends the run. The next run is checked on its own.

The comparison repeats with current evidence and definitions at each admission, before
an execution is created and for the exact request before `run_step` is sent or sent
again. Edits and lost credentials therefore take effect before the next launch.

A mismatch never changes the provider, pin, session or owner. An assigned run waits on
its machine with the code `missing_execution_profile` and continues when the evidence
fits. Work that the daemon has already accepted is not interrupted.

`blockingSteps` on `placementDecisions` and `admissionDiagnosis` names the workflow,
step, combination and `problem`:

| `problem` | Meaning |
| --- | --- |
| `missing` | The pair is not reported |
| `unavailable`, `unknown` | The reported status |
| `stale` | The evidence expired |
| `operation_unsupported` | The pair does not support the step type |
| `model_unsupported` | The explicit model is not in `models` |

### Daemons without this report

They keep their earlier treatment. Without `requireCapabilities` nothing is compared.
With it, the provider names configured on mandatory steps, now including later ones,
must be true in `capabilities.providers`. Otherwise the reason is `missing_capability`.
The name alone does not prove the harness or model, so a launch can still fail there.

## Dependency inputs

A dependency first waits until its blocker is complete. In a distributed tree the
blocker's work can then be on another machine, so the dependent also needs its input.

| `input` | The dependent can start on a machine when |
| --- | --- |
| `SOURCE` (default within a project) | It can read every published commit of the blocker. Without published commits, it is the machine where the blocker's work was done |
| `ARTIFACT` | An artifact with the logical name `artifactName` is attached to the blocker task. Sacrum stores artifacts, so every machine can read them |
| `CONTROL` (default across projects) | Always. The dependency only orders the work and no files are needed |

```graphql
mutation {
  setTaskDependencyInput(taskId: "...", dependsOnId: "...", input: ARTIFACT, artifactName: "report") { input }
  setTaskPublishedRevisions(taskId: "...", revisions: ["0123456789abcdef0123456789abcdef01234567"]) { id }
}
```

- A blocker can be in [another project](domain-model.md#dependencies-between-projects). Its
  commits must then be readable in the blocker's project, and its artifact is looked up there.
- Every dependency is checked on its own and one machine must satisfy all of them.
- Dependencies of a ticket's ancestors count as well for `SOURCE`, because a ticket can be
  placed away from its epic.
- The work of a blocker includes that of its descendants. If it was done on several
  machines, no machine has all of it until commits are published on the blocker.
- A blocker on which no daemon ever worked and that published nothing has no recorded
  work to protect, and its dependents start anywhere. Publish its commits to have them
  checked.
- A command that no daemon accepted is not work. It neither moves the blocker's work to
  another machine nor ends the input checks of its run. This covers commands still waiting
  for a receipt and failed deliveries. Work that a daemon accepted and then failed counts.
- `setTaskPublishedRevisions` replaces up to 32 full commit IDs. State only commits that
  are on a remote and together contain the work. A new run of the task clears them.
- Inputs are checked at admission, before an execution is created and before `run_step`
  is sent or sent again. Once a daemon accepts work of the run, they are not checked again.

Sacrum never asks a daemon to commit, push, fetch or move files, and `run_step` is
unchanged. Whoever publishes the work does so explicitly.

### Proving access to a commit

Read `project.requiredRevisions` with the daemon's access token. It lists the published
commits of this project that unfinished dependents in any project need, those of the
latest completed blocker first. Look for each one in the project's own checkout and its
declared repositories, and report the ones that can be read there.

```json
{
  "version": 1,
  "revisions": {
    "version": 1,
    "ttl_seconds": 90,
    "entries": [
      {"project_id": "417cc959-76bc-4918-b9e3-892530a4ecc5",
       "revision": "0123456789abcdef0123456789abcdef01234567"}
    ]
  }
}
```

List a commit only if the object itself is present, for example after
`git cat-file -e <revision>^{commit}`. Expiry, replacement, disconnects and
`unknown_project` work as for capability evidence. There are up to 128 entries. An
accepted message is acknowledged with `"revisions_version": 1`. An older server ignores
the object and omits that field.

A daemon that does not send this report proves a commit only by having it checked out: the
`revision` of its fresh, ready project checkout.

### Waiting for an input

The code is `dependency_inputs_unavailable` and the category `MISSING_EVIDENCE`. The run
stays queued without an execution and is checked at every recovery scan. `unmet` says what
was found:

```text
task:<id> unpublished work (on location <id>)
task:<id> revision:<commit> (not reported)
task:<id> artifact:<name> (missing)
```

For a revision, `not reported` means that the daemon sent no such report since it
connected, `missing` that its report omits the commit and `stale` that the report expired.
To continue, do one of the following:

- Reconnect the machine with the work, or clear the dependent's pin or workspace that
  excludes it.
- Push the work, publish its commits and fetch them on the dependent's machine.
- Attach the artifact.
- Declare the dependency as `CONTROL`.

A task without a run does not get one while its input is missing. `runWorkflow` returns the
same text as an error. Tickets of a running epic already have a run.

## Enforcement flags

Both flags are off by default and independent. Only `requireCapabilities` reads policies,
repositories and capability evidence. Without it, saving a policy changes no placement
decision. With it, a project without a policy keeps its earlier decisions. Inference evidence applies under every combination, because it protects the
launch itself and is not a project preference.

| `requireLocations` | `requireCapabilities` | Admission today |
| --- | --- | --- |
| false | false | Any connected daemon, in ID order. Policy and readiness are informational |
| true | false | The location must be allowed by the owner, freshly ready and not absent |
| false | true | The same checkout rule, plus an online and healthy daemon, `placementRequirements`, the effective policy, the providers of mandatory steps, free slots and requested resources |
| true | true | Same as `requireCapabilities` alone |

Allowing a location with `setProjectLocation` is permission, not enforcement. It has
an effect on placement only when one of the flags is set.

## Adoption and rollback

Deploy the additive migration and server first. Existing projects have no declared
repositories and no policy, and version 0 and 1 reports keep their replies. Clients
can detect the GraphQL fields by introspection and must not present a policy as saved
when they are missing.

Policies saved while they were not enforced take effect with this server wherever
`requireCapabilities` is already true. Before upgrading, check `effectivePlacementPolicy`
there and that the machines send version 2 inventories and capability evidence. Afterwards
`placementDecisions` shows what is missing. To stop enforcing a policy, clear it or turn
`requireCapabilities` off.

Inference evidence needs no migration or setting. It takes effect for each daemon once
that daemon reports it. To roll back, run a daemon version that does not send it.

An older server ignores the stored values and keeps them. Reverting the migration
deletes repositories, policies and observations.

Dependency inputs need an additive migration. Existing dependencies become `SOURCE`, and
only distributed trees check that input. To roll back, set `SACRUM_DISTRIBUTED_TICKETS=false`:
new trees return to root affinity, and trees that already exist keep the check until they
finish. See [Distributed tickets](client-taskrun-contract.md#distributed-tickets). Reverting
the migration deletes the declarations and published commits.

Failed deliveries are marked on the execution by another additive migration, which also
marks earlier ones from the outcome of their run. A failed delivery without a run keeps
counting as accepted work. So does one written by an older server after the migration, so
stop older workers first.

## Fixtures

These files in `test/support/fixtures/` are language-neutral and run against the
server in `placement_contract_test.exs`.

| File | Contents |
| --- | --- |
| `placement_policies.json` | GraphQL `input` and the `stored` result, or the `error` field path |
| `capability_evidence.json` | Daemon `report`, `age_seconds`, and the resulting `entries` or rejection `reason`. Null entries mean no evidence |
| `inference_evidence.json` | The same for the `inference` object |
| `revision_evidence.json` | Daemon `report`, `age_seconds`, and per commit the `problem` that the project ending in `9b01` has with it, or the rejection `reason`. Null means proven |
| `repository_inventories.json` | Snapshots in order, with `accepted` repository IDs or a `reason`, and the resulting state per repository after `age_seconds`. Insert the `generation` from `inventory_open` |

They assume a project that declares the repositories ending in `9a01`
(`example.com/team/market_processor`) and `9a02` (`example.com/team/trade_gateway`),
an owned project ending in `9b01`, and IDs ending in `9aff` that belong to nobody in
the account.
