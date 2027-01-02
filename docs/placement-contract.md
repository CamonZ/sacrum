# Placement Contract

How a project says what its work needs, and how machines say what they have.
The two never mix. Owners write policy over GraphQL. Daemons report observations
that expire, and no observation changes a policy.

This release stores and returns these values. **It does not enforce them.** See
[Enforcement flags](#enforcement-flags).

| Value | Written by | Read from |
| --- | --- | --- |
| Declared repositories | Owner: `createProjectRepository`, `updateProjectRepository`, `deleteProjectRepository` | `project.repositories` |
| Project defaults | Owner: `setProjectPlacementPolicy` | `project.placementPolicy` |
| Ticket additions | Owner: `setTaskPlacementAdditions` | `task.placementAdditions`, `task.effectivePlacementPolicy` |
| Repository observations | Daemon: `checkout_inventory` version 2 | `project.repositories.locations` |
| Tool and service observations | Daemon: `evidence` in `report` or `heartbeat` | `daemon.capabilityEvidence` |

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

## Enforcement flags

Both flags are off by default and independent. Neither reads the values on this page
yet. Saving a policy changes no placement decision under any combination.

| `requireLocations` | `requireCapabilities` | Admission today |
| --- | --- | --- |
| false | false | Any connected daemon, in ID order. Policy and readiness are informational |
| true | false | The location must be allowed by the owner, freshly ready and not absent |
| false | true | The same checkout rule, plus an online and healthy daemon, `placementRequirements`, the step's provider, free slots and requested resources |
| true | true | Same as `requireCapabilities` alone |

Allowing a location with `setProjectLocation` is permission, not enforcement. It has
an effect on placement only when one of the flags is set.

## Adoption and rollback

Deploy the additive migration and server first. Existing projects have no declared
repositories and no policy, and version 0 and 1 reports keep their replies. Clients
can detect the GraphQL fields by introspection and must not present a policy as saved
when they are missing.

An older server ignores the stored values and keeps them. Reverting the migration
deletes repositories, policies and observations.

## Fixtures

These files in `test/support/fixtures/` are language-neutral and run against the
server in `placement_contract_test.exs`.

| File | Contents |
| --- | --- |
| `placement_policies.json` | GraphQL `input` and the `stored` result, or the `error` field path |
| `capability_evidence.json` | Daemon `report`, `age_seconds`, and the resulting `entries` or rejection `reason`. Null entries mean no evidence |
| `repository_inventories.json` | Snapshots in order, with `accepted` repository IDs or a `reason`, and the resulting state per repository after `age_seconds`. Insert the `generation` from `inventory_open` |

They assume a project that declares the repositories ending in `9a01`
(`example.com/team/market_processor`) and `9a02` (`example.com/team/trade_gateway`),
an owned project ending in `9b01`, and IDs ending in `9aff` that belong to nobody in
the account.
