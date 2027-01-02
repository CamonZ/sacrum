# GUI/CLI TaskRun Contract

This document is the client-facing contract for the TaskRun lifecycle changes shipped through the TaskRun epic and the `human_input` workflow step work.

For the canonical backend model, see [Domain Model: Status and Run State](domain-model.md#status-and-run-state). This document translates that model into GUI and CLI implementation guidance.

The most important migration is:

> Do not use `Task.status` to represent active automation. Use `runControls`, `activeRun`, and `TaskRun.status`.

## Client Mental Model

Sacrum now separates four different questions:

| Question | Field to use | Client interpretation |
|----------|--------------|-----------------------|
| What is this task? | `Task` | The durable work item: title, hierarchy, workflow assignment, current step, sections, refs. |
| Where is the task in the workflow? | `Task.workflow`, `Task.currentStep` | The current workflow position. |
| Is automation currently running or waiting? | `TaskRun.status` | The durable run lifecycle. |
| What happened during an individual attempt? | `StepExecution.status` | Attempt history, rendered config/output/logs/LLM metadata. |

`TaskRun` is not a replacement for `Task`. It is a run session for automation over a task. A task can have many historical TaskRuns, but should be represented with at most one active run in normal client state.

See [Domain Model: Status and Run State](domain-model.md#status-and-run-state) for the source-of-truth field ownership.

## Representing TaskRuns

Recommended client state shape:

```ts
type TaskRunStatus =
  | "queued"
  | "executing"
  | "waiting"
  | "stopping"
  | "stopped"
  | "completed"
  | "failed";

type TaskRunSummary = {
  id: string;
  taskId: string;
  projectId: string;
  status: TaskRunStatus;
  startedAt: string;
  endedAt: string | null;
  stopRequestedAt: string | null;
  latestStepExecutionId: string | null;
  outcomeKind: "run_boundary" | string | null;
  outcomeContext: Record<string, unknown> | null;
  maxConcurrency: number | null;
  parentTaskRunId: string | null;
  rootTaskRunId: string | null;
  triggeredByStepExecutionId: string | null;
};

type TaskRunControls = {
  runnable: boolean;
  stoppable: boolean;
  disabledReasonCode:
    | "active_run"
    | "archived"
    | "blocked"
    | "completed"
    | "missing_workflow"
    | "orchestrator_active"
    | "stale_active_run"
    | "stopping"
    | null;
  disabledReason: string | null;
  activeRun: TaskRunSummary | null;
};

type TaskRowState = {
  task: Task;
  workflowPosition: WorkflowStep | null;
  runControls: TaskRunControls;
  runHistory?: TaskRunSummary[];
};
```

The GUI can store this as `TaskRowState`; the CLI can compute the same shape transiently for list/detail commands.

### Status Display Rules

| `TaskRun.status` | Active? | Terminal? | Suggested label | Controls |
|------------------|---------|-----------|-----------------|----------|
| `queued` | yes | no | Queued | Stop if `runControls.stoppable` |
| `executing` | yes | no | Running | Stop if `runControls.stoppable` |
| `waiting` | yes | no | Waiting | Stop if `runControls.stoppable` |
| `stopping` | yes | no | Stopping | Disable Run and Stop |
| `stopped` | no | yes | Stopped | Historical |
| `completed` | no | yes | Completed | Historical |
| `failed` | no | yes | Failed | Historical |

Display `waiting` as active work, not as a completed or idle state. A waiting run may be blocked on child runs, a `human_input` step, or another orchestrated wait.

When `status == "stopped"` and `outcomeKind == "run_boundary"`, label the run
as a run boundary in history. The task is still incomplete. `outcomeContext`
contains `reason: "stop_step"` and the stop step ID; the next Run action
creates a new TaskRun and moves past the stop step before dispatching work.
This is a new run, not a resume action. Stop steps are not sent through the
daemon `run_step` command.

See [Domain Model: TaskRun.status](domain-model.md#taskrunstatus) for canonical lifecycle values and predicate semantics.

### Current Attempt

Use `TaskRun.latestStepExecutionId` and `TaskRun.latestStepExecution` for the current or most recent attempt in the run.

Do not derive run failure from `StepExecution.status == "failed"`. A failed step execution can be retried while the TaskRun remains active. Show the failed attempt in history, but keep the task row in an active/stoppable state if `activeRun.status` is still `queued`, `executing`, or `waiting`.

See [Domain Model: StepExecution.status](domain-model.md#stepexecutionstatus) for the attempt-level status boundary.

### Run History

Use `projectRunHistory(projectId)` for a project-wide, paginated run history (one request per page, independent of the project's task count), `resolveTaskRun(taskId, taskRunId)` to resolve a task's selected/active/latest run without loading full run history, `taskRunExecutions(taskRunId, beforeCursor, limit)` for a lightweight newest-first execution index (including logless steps), and `stepExecutionLogHistory(taskRunId, stepExecutionId, beforeCursor, limit)` (or run-wide `taskRunLogHistory`) for bounded newest-first log history. `taskRunTrace(rootTaskRunId)` and `sessionLogs(stepExecutionId)` are legacy full-history reads guarded by server size limits and should not be used to open arbitrary runs.

Do not infer TaskRun parentage from task hierarchy. Parent/child run lineage is explicit:

- `parentTaskRunId`
- `rootTaskRunId`
- `triggeredByStepExecutionId`

If those fields are null, treat the run as a standalone/root run, even if the task has a parent task.

See [Domain Model: Child Run Lineage](domain-model.md#child-run-lineage) for the backend lineage rule.

### TaskRun Concurrency

`runWorkflow` accepts an optional `maxConcurrency` positive integer. The value
limits the number of concurrently executing step attempts in the entire root
TaskRun tree. A child run does not get a separate budget: its
`rootTaskRunId` identifies the shared scope, and its `maxConcurrency` read is
the effective inherited root limit.

The limit is evaluated together with the selected daemon's in-memory admission
limit. The task-run tree remains pinned to that daemon for the lifetime of the
coordinator.
There is no implicit fleet-wide execution-pool limit. Omit
`maxConcurrency` or pass `null` to use only daemon admission. The root limit is
chosen when the active root run is created and is not changed by reusing that
run. Admission occupancy is process-local; it is not persisted as a separate
step-attempt ledger.

Clients should start runs through `runWorkflow`; they should not send
`parentTaskRunId` or `rootTaskRunId` when creating a run. The TaskOrchestrator
owns step dispatch and applies the root run's concurrency scope to every
attempt.

## Task Status Compatibility

`Task.status` remains in GraphQL and filters for compatibility, but new derivations only write:

- `ready`
- `done`

Older rows and filters may still contain `running` or `waiting`, but new GUI/CLI work should not depend on those values.

See [Domain Model: Task.status](domain-model.md#taskstatus) for the compatibility contract.

Replace old client behavior like:

```graphql
tasks(projectId: "...", status: "running") { id title status }
```

with either:

```graphql
tasks(projectId: "...") {
  id
  title
  runControls {
    activeRun { id status }
  }
}
```

or task-specific queries such as `activeRun(taskId: "...")`.

## GraphQL Contract

### Task List / Detail

Use this shape for task list rows and task detail headers:

```graphql
query TaskList($projectId: Uuid4!) {
  tasks(projectId: $projectId) {
    id
    title
    status
    workflowId
    currentStepId
    currentStep {
      id
      name
      stepType
      outputSchema
      prompt
    }
    runControls {
      runnable
      stoppable
      disabledReasonCode
      disabledReason
      activeRun {
        id
        taskId
        projectId
        status
        startedAt
        endedAt
        stopRequestedAt
        latestStepExecutionId
        outcomeKind
        outcomeContext
        parentTaskRunId
        rootTaskRunId
        triggeredByStepExecutionId
        latestStepExecution {
          id
          taskRunId
          stepName
          status
          output
          handoff
          insertedAt
          updatedAt
        }
      }
    }
  }
}
```

Use `runControls.runnable` and `runControls.stoppable` directly for Run/Stop button state. Do not recalculate these rules in the client.

### Pipeline Summary

Pipeline clients should use `pipelineCounts` as the canonical per-step summary.
`activeCount` is a scalar convenience alias for `pipelineCounts.active`.
`runningCount` remains available during client migration, but it is a
compatibility alias for the same active `TaskRun.status` count; it is not based
on `StepExecution.status`.

```graphql
query PipelineSummary($projectId: Uuid4!) {
  pipelineSummary(projectId: $projectId) {
    id
    name
    workflowSteps {
      id
      name
      taskCounts {
        epic
        ticket
        task
      }
      activeCount
      runningCount
      pipelineCounts {
        epic
        ticket
        task
        active
      }
    }
  }
}
```

Task buckets count non-archived tasks at each step. The active bucket counts
active `TaskRun` rows for those tasks with statuses `queued`, `executing`,
`waiting`, or `stopping`.

### Run Workflow

```graphql
mutation RunWorkflow($taskId: Uuid4!, $maxConcurrency: Int) {
  runWorkflow(taskId: $taskId, maxConcurrency: $maxConcurrency) {
    id
    taskId
    projectId
    status
    maxConcurrency
    startedAt
    latestStepExecutionId
  }
}
```

After this mutation, refresh the task row or rely on `task_run_created` / `task_run_updated` WebSocket events.

If the task is currently positioned on a stop step after a prior run boundary,
`runWorkflow` creates a new TaskRun, bypasses the stop step, and continues from
its single outgoing transition. The historical stopped run remains unchanged.
When that transition carries a `resume` or `fork` session directive, the new
run's first `llm_inference` execution continues the stopped run's conversation
(see "Run entry session directives" in the domain model); if the stopped run
has no completed turn for the named step, the new run fails with
`outcome_kind: "dispatch_failed"` instead of starting a new conversation.

### Stop Run

Prefer stopping by `taskRunId` when the client already has `runControls.activeRun.id`.

```graphql
mutation StopRun($taskRunId: Uuid4!) {
  stopRun(taskRunId: $taskRunId) {
    id
    taskId
    status
    stopRequestedAt
    endedAt
  }
}
```

`stopRun(taskId: ...)` is also valid. Provide exactly one of `taskId` or `taskRunId`; providing both is an error. Calling `stopRun(taskId: ...)` when no active run exists returns `null`.

### Task Run History

```graphql
query TaskRuns($taskId: Uuid4!) {
  taskRuns(taskId: $taskId) {
    id
    taskId
    status
    startedAt
    endedAt
    latestStepExecutionId
    outcomeKind
    outcomeContext
  }
}
```

### Project Run History

```graphql
query History($projectId: Uuid4!, $afterUpdatedAt: Datetime, $afterId: Uuid4) {
  projectRunHistory(
    projectId: $projectId
    afterUpdatedAt: $afterUpdatedAt
    afterId: $afterId
    limit: 50
    includeCompleted: false
    search: "parser"
  ) {
    hasMore
    hiddenCompletedCount
    entries {
      taskRun { id taskId status updatedAt parentTaskRunId rootTaskRunId }
      task { id title level parentId workflowId workflowName completedAt }
    }
  }
}
```

Entries are ordered by `updatedAt`, then `id`, descending. To resume, pass the
`updatedAt` and `id` of the last entry already held (both or neither); keep the
cursor from the fetched page, because realtime updates move a cached run's
`updatedAt`. `limit` is 1 to 200 (default 50). Runs of archived tasks are never
history. Without `includeCompleted`, runs of completed tasks and runs that
finished `completed` or `stopped` are skipped; `hiddenCompletedCount` counts the
matching finished runs of open tasks that the filter hid (zero with
`includeCompleted`). `search` is trimmed and case-insensitive, matching a run or
task id prefix or a task title substring. History entries expose a scalar-only `taskRun` snapshot; association fields,
`workspace`, and `maxConcurrency` are unavailable, keeping query count fixed.

Apply `task_run_created` and `task_run_updated` events to cached pages and reload loaded pages after a
websocket reconnect rather than refetching per task.

### Bounded Execution-First & Single-Run Log History

To open a task's run conversation without loading full history or skipping logless steps (such as a newly started retry, `finish`, `wait_children`, or failed execution):

1. Call `resolveTaskRun(taskId, taskRunId)` — honors an explicit `taskRunId`, otherwise returns the task's active run or most recently started run (`startedAt` falling back to `insertedAt`, then `id`, descending; `null` if none exists).
2. Call `taskRunExecutions(taskRunId, beforeCursor, limit)` — returns a newest-first scalar execution index (`id`, `stepName`, `stepType`, `status`, `hasLogs`, timing, and attempt identity; excludes `config`, `output`, `context`, `handoff`, and `sessionLogs`). Use `taskRunExecution(taskRunId, stepExecutionId)` for direct lookup of a single execution.
3. Call `stepExecutionLogHistory(taskRunId, stepExecutionId, beforeCursor, limit)` — returns the execution's metadata (even when `entries` is empty) and its newest-first bounded log page. When exhausted, move to the preceding execution in `taskRunExecutions`.

```graphql
query OpenTaskRun($taskId: Uuid4!, $taskRunId: Uuid4) {
  resolveTaskRun(taskId: $taskId, taskRunId: $taskRunId) {
    id
    taskId
    status
    latestStepExecutionId
    startedAt
    endedAt
  }
}

query TaskRunExecutions($taskRunId: Uuid4!, $beforeCursor: String, $limit: Int) {
  taskRunExecutions(taskRunId: $taskRunId, beforeCursor: $beforeCursor, limit: $limit) {
    taskRun { id status }
    hasMore
    nextCursor
    entries {
      id
      stepName
      stepType
      status
      hasLogs
      durationMs
      conversationRootExecutionId
      forkedFromExecutionId
      insertedAt
      updatedAt
    }
  }
}

query StepExecutionLogHistory(
  $taskRunId: Uuid4!
  $stepExecutionId: Uuid4!
  $beforeCursor: String
  $limit: Int
) {
  stepExecutionLogHistory(
    taskRunId: $taskRunId
    stepExecutionId: $stepExecutionId
    beforeCursor: $beforeCursor
    limit: $limit
  ) {
    taskRun { id status }
    stepExecution { id stepName stepType status hasLogs insertedAt }
    hasMore
    nextCursor
    entries {
      id
      stepExecutionId
      projectId
      content
      contentBytes
      oversized
      format
      logicalKey
      itemStartedAt
      insertedAt
      updatedAt
    }
  }
}
```

`taskRunLogHistory(taskRunId, beforeCursor, limit)` also remains available for run-wide newest-first log paging with scalar `stepExecution` context on each entry.

- **Ordering:** Executions are ordered newest-first by `(insertedAt DESC, id DESC)`. Logs within an execution are ordered newest-first by `(insertedAt DESC, id DESC)`. Reverse each page locally for chronological display, and merge live `session_log_created` events by `id`.
- **Cursors:** Pass `nextCursor` as `beforeCursor` to fetch strictly older entries. Cursors are type-tagged per query (`taskRunExecutions`, `stepExecutionLogHistory`, `taskRunLogHistory`). When `hasMore` is `false`, `nextCursor` is `null`.
- **Server limits & oversized entries:** `limit` accepts `1` to `200` (default `50`). Each log page enforces both a page byte budget (default 2 MiB) and a hard per-entry byte ceiling (default 512 KiB) **before** loading `content` from PostgreSQL. An entry exceeding the per-entry ceiling is returned with `oversized: true`, `content: null`, and its exact `contentBytes`, while `nextCursor` continues past it so older history stays reachable.
- **Scalar context:** `taskRun`, `stepExecution`, and `sessionLog` expose scalar fields only, keeping SQL query count fixed per page.

| Error `code` | Meaning |
|--------------|---------|
| `invalid_limit` | `limit` is outside `1..200`. |
| `invalid_cursor` | `beforeCursor` is malformed, oversized, wrong kind, or unsupported version. |
| `history_read_limit_exceeded` | Legacy full-history read (`taskRunTrace`, `sessionLogs`, or `StepExecution.sessionLogs`) exceeded the server's safe execution/log/byte budget (including execution `output`/`context`/`config`/`handoff` bytes) before materialization; migrate callers to `resolveTaskRun`, `taskRunExecutions`, and `stepExecutionLogHistory` instead of retrying an unbounded read. |

### Replaying Runs and Original Evidence

Use these queries to rebuild a timeline, including after a disconnect, and to
see what each attempt really ran with.

```graphql
query Timeline($project: Uuid4!, $root: Uuid4, $before: String) {
  taskRunTimeline(projectId: $project, rootTaskRunId: $root, beforeCursor: $before) {
    entries { id taskId status parentTaskRunId rootTaskRunId triggeredByStepExecutionId insertedAt }
    hasMore
    nextCursor
  }
}

query Evidence($run: Uuid4!, $execution: Uuid4!) {
  stepExecutionEvidence(taskRunId: $run, stepExecutionId: $execution) {
    stepExecution { id stepName status attempt retryOfExecutionId }
    redacted
    renderedConfig
    session { resumeSessionId conversationRootExecutionId forkedFromExecutionId }
    nativeSessionId
    routing {
      mode configVersion matchedRuleId usedDefault sourceExecutionId
      destinationType destinationId context session handoff
    }
    sourceRevision
    artifacts { artifactId revision filename writtenAt }
    unavailable { field reason }
  }
}

query Version($artifact: Uuid4!, $revision: Int!) {
  artifactRevision(artifactId: $artifact, revision: $revision) {
    filename body producingExecutionId writtenAt
  }
}
```

- **Runs:** `taskRunTimeline` returns runs in every status, archived tasks
  included, by `(insertedAt DESC, id DESC)`. `taskId` narrows to one task and
  `rootTaskRunId` to a root run and all its descendants. Unlike
  `projectRunHistory`, a run never moves when it changes. `limit`, cursors and
  error codes follow the bounded history queries above.
- **Attempts:** `taskRunExecutions` entries carry `attempt` and
  `retryOfExecutionId`. An execution retries the one before it when that one
  failed at the same step. Returning to a step through a loop starts again at 1.
- **Reconnect:** resume an interrupted pass with the cursor you hold. It never
  repeats a row. Then rejoin the channel, buffer events, and reload runs and
  `taskRunExecutions` from the first page, replacing rows by `id`. The reload
  picks up status changes and rows inserted or committed after the pass began.
- **Evidence:** values come from the execution and the artifact versions it
  produced, so later workflow, checkout or artifact changes do not alter them.
  Deleting a workflow step keeps its executions and clears their `stepId`.
- **Unavailable fields:** an evidence field is null exactly when `unavailable`
  lists it. `NOT_APPLICABLE` means the step type never has it. `NOT_RECORDED`
  means nothing was captured, or not yet. It applies to executions older than
  the capture, to a missing or stale checkout report and to artifacts written
  without a known producer.
- **`renderedConfig`** is the config the attempt used, with snake_case keys.
  The prompt is `prompt`, or `question` for `human_input` and `script` for
  `execute`.
- **`sourceRevision`** is the commit the location's checkout last reported
  before dispatch. It is not the HEAD of the task's worktree, which daemons do
  not report.
- **Credentials:** values under credential names and flags, credential
  assignments, URL passwords, private keys and common token formats become
  `[REDACTED]`, and `redacted` is true. `${NAME}` references stay visible. This
  applies to `renderedConfig`, `routing` and the timeline's `outcomeContext`.
  A secret written as ordinary prose cannot be recognized. `stepExecution`,
  `taskRun` and artifact bodies still return stored values unmasked.

### Single Run Trace (Legacy)

`taskRunTrace` returns one `TaskRun` and its directly attached attempts and logs. It enforces safe legacy execution-count, log-count, and total-byte budgets (accounting for both log bodies and execution `output`/`context`/`config`/`handoff` fields) before materializing rows; runs exceeding those limits fail with `history_read_limit_exceeded` instead of silently truncating. Migrate chat and trace viewers to `resolveTaskRun`, `taskRunExecutions`, and `stepExecutionLogHistory`. It does not include parent, child, sibling, grandchild, or legacy task-level executions.

```graphql
query TaskRunTrace($rootTaskRunId: Uuid4!) {
  taskRunTrace(rootTaskRunId: $rootTaskRunId) {
    rootTaskRunId
    taskRuns {
      id
      taskId
      status
      parentTaskRunId
      rootTaskRunId
      triggeredByStepExecutionId
      latestStepExecutionId
      outcomeKind
      outcomeContext
      startedAt
      endedAt
    }
    stepExecutions {
      id
      taskId
      taskRunId
      workflowId
      stepName
      status
      stepType
      output
      context
      transitionResult
      handoff
      sessionInputTokens
      sessionCacheReadInputTokens
      sessionOutputTokens
      sessionTotalTokens
      contextWindowInputTokens
      contextWindowCacheReadInputTokens
      contextWindowTotalTokens
      insertedAt
      updatedAt
      sessionLogs {
        id
        content
        format
        logicalKey
        itemStartedAt
        insertedAt
      }
    }
    sessionLogs {
      id
      stepExecutionId
      content
      format
      logicalKey
      itemStartedAt
      insertedAt
    }
  }
}
```

For a completed local deterministic route, read the audit from the same
`StepExecution` row: `context.route` contains the mode, source execution ID,
configuration version, matched rule ID, default-use flag, and evaluated context
snapshot. Parse `transitionResult` for the canonical `{ dest_id,
transition_type }` target and read `handoff` for the carried payload. The
`output` field is ordinary step output, not a route-audit substitute. A
non-route execution leaves `context.route` absent and its route-specific
`transitionResult`/`handoff` values null unless independently populated by the
existing execution contract.

For configured deterministic routes, that carried payload is produced only by
the selected rule/default `handoff` template. An omitted template or `{}` means
no destination `execution.handoff`; transition target metadata remains only in
`transitionResult`, never in the handoff object.

### Workflow Step Type and Config

Historical provider-inference `execute`/`evaluate` steps were migrated to
`llm_inference`. The new `execute` type is a provider-independent script
evaluated by the daemon's runtime; it has no harness. `evaluate` remains
unsupported. `llm_inference` remains the daemon-driven prompt step.
`structured_inference` is also daemon-driven; its completed `output` is the
provider's JSON answers map, keyed by the `questions` in its execution `config`.

`StepExecution.prompt` has been removed. `StepExecution.config` is the
`WorkflowStepConfig` union the execution ran with, templates rendered: read the
rendered prompt from `config { ... on LlmInferenceStepConfig { prompt } }`,
the resolved structured-inference input from `StructuredInferenceStepConfig.state`,
and execute script/context/schema from `ExecuteStepConfig`. On dispatched
execute attempts, `config.context` is the entire typed `PromptContext` used for
rendering: `task`, `execution`, `inputs`, `steps`, `workflow`, and `artifacts`.
It preserves present null/false/empty values and literal template-looking data;
missing optional fields stay absent. Named-step and previous outputs use only
the current TaskRun's completed attempts and their snapshot schemas. Artifact
bindings contain identities only. `config.context` is null on definitions and
unrendered execution configs; it cannot be authored or overwritten by clients.
The separate mutable `StepExecution.context` metadata/audit field is unchanged.
It is null for `human_input`, `stop`, and `finish` executions. Channel
`step_execution_*` payloads carry `config` in place of `prompt` (CDC
after-images include the `__type__` tag, as for workflow steps).

Type-specific settings are exposed as the typed `config` union (see
`docs/domain-model.md`, "Step types and step configuration"):

```graphql
currentStep {
  id
  stepType
  config {
    ... on LlmInferenceStepConfig { version prompt outputSchema agents skills agentConfig }
    ... on StructuredInferenceStepConfig { version provider model state questions }
    ... on ExecuteStepConfig { version script context outputSchema }
    ... on RouteStepConfig { version routeConfig }
    ... on WaitChildrenStepConfig { version outputSchema }
    ... on HumanInputStepConfig { version role question artifact outputSchema }
  }
}
```

`config` is `null` for `stop` and `finish`. The former flat
`prompt`, `outputSchema`, `agents`, `skills`, `agentConfig`, and `routeConfig`
fields and mutation arguments (and `clearOutputSchema`) are gone. Writes send
`config` (snake_case JSON keys); updates change only the fields sent, and
`stepType` cannot be changed after creation. Validation errors for step
settings arrive per embedded field (for example
`config.route_config: $.version: only version 1 is supported`); graph-level
route validation errors still arrive on `route_config`. `step_created` and
`step_updated` channel payloads carry `config` in place of the flat fields.

`createWorkflowStep` accepts an omitted `harness` only for `execute`; other
types retain their existing requirement. Execute rejects provider settings and
a non-null harness. Its authored config requires `version: 1`, non-blank
`script`, and a valid `output_schema`; obsolete `input` and authored `context`
keys are rejected. Script/template failures and context-bound violations prevent
dispatch. The daemon request has explicit `step_type: "execute"` and snapshot
`version`, `script`, complete JSON `context`, and `output_schema` fields alongside
the existing identity/worktree envelope. The daemon owns scripting-engine choice
and native namespace binding. Consumers of the earlier execute PoC `input`
payload must adopt this context contract; existing inference payloads are unchanged.
Completion and failure still use the existing execution and TaskRun lifecycle.

## WebSocket Contract

For the complete WalEx CDC mapping, payload completeness rules, daemon-event
exclusions, and snapshot/reconnect recovery contract, see
[WalEx CDC GUI Projection Contract](vtb://artifact/67649d4c-8f2f-43b4-a03a-8a7bc7f9afe6).

A transaction too large to project is a CDC gap: Sacrum skips it and
disconnects the sockets of every user owning one of its rows. Treat a socket
disconnect as a gap and refetch snapshots on reconnect.

Connect with the API token, then join:

```text
project:<project_id>
```

Default clients receive UI-facing events. Daemon clients use `client_type: "daemon"` and only receive daemon commands.

Handle these events for run-aware GUI/CLI state:

| Event | Client action |
|-------|---------------|
| `task_created` | Upsert the task row and seed `task.runControls` from the included server-computed `run_controls`; this is complete even before a `TaskRun` exists. |
| `task_updated` | Replace the task row and `task.runControls` from the included server-computed `run_controls`. The payload reflects post-commit active-run state, including a task/run transaction committed together, so no refetch is needed. |
| `task_deleted` | Remove the task and its cached controls. Do not recalculate controls for a missing task. The payload carries before-image `current_step_id`, `workflow_id`, `level`, and `archived` so clients can remove the task from pipeline buckets without a position cache. |
| `task_parent_changed` | Move a task between local tree buckets using `from_parent_id` and `to_parent_id`; replace the full row from the paired `task_updated` payload. |
| `task_dependency_created` / `task_dependency_deleted` | Add/remove blocker edges in dependency views by id or by `task_id` + `depends_on_id` without refetching the task list. An edge between projects arrives on both project channels with `project_id` (dependent) and `depends_on_project_id` (blocker). Changes of a blocker in another project arrive only on that project's channel or `accounts:me`. |
| `step_execution_created` | Append attempt history; update latest execution view if it belongs to the active run. Do **not** use this as a from/to step signal for pipeline counts; not every step transition dispatches a new execution. |
| `step_execution_status_changed` | Update attempt history. Do not infer run terminal state from this alone. |
| `task_run_created` | Upsert TaskRun and replace `task.runControls` with payload `run_controls` when present. |
| `task_run_updated` | Upsert TaskRun and replace `task.runControls` with payload `run_controls`; TaskRun events remain authoritative replacement updates after task events. |
| `task_run_step_changed` | Emitted whenever a task's `current_step_id` changes while a TaskRun exists, and at run-end paths (completion, retry exhaustion, stop). Lets pipeline views decrement the `from_step_id` bucket and increment the `to_step_id` bucket without refetching. |
| `task_step_changed` | Emitted whenever a task's `current_step_id` changes outside orchestrator execution (manual `assign_workflow`, `advance_to_step`, `move_to_step`). Same pipeline use as `task_run_step_changed`, without `task_run_id` / `status` since no run is involved. |
| `session_log_created` | Append log to the matching step execution, or replace the entry with the same `id`. New events include the required `harness:<event_id>` logical key. Every event is broadcast once, as soon as `createSessionLog` accepts it, carrying the row id it will be stored with; `session_logs` is not in the CDC publication, so no second copy follows when the row commits. Only completed items are stored: text and reasoning deltas, tool input/progress deltas (`tool_call`/`tool_output` with `semantics: delta`) and superseded tool snapshots (for example a `running` `tool_output`) are broadcast but never stored, so they are absent from history. A tool item (`tool_call`, `tool_output`, `file_change` sharing a `tool_call_id`) is stored once it reaches a terminal status, as its latest snapshot per event type; text is stored as its final snapshot. Items still open when their stream's `turn_finished`/`run_finished`/`session_closed` arrives, or when the step's status changes, are stored as they stand. A delta may be delivered more than once. A `usage` event is stored whatever its `semantics`, since it carries the token counts. Order items by `item_started_at` (see "Session-log item order"). |
| `code_ref_created` / `code_ref_updated` / `code_ref_deleted` | Upsert/remove task or section code references in detail/evidence stores by id. |
| `artifact_created` / `artifact_updated` / `artifact_deleted` | Upsert/remove project-scoped file rows by id, including full file bodies. |
| `artifact_link_created` / `artifact_link_updated` / `artifact_link_deleted` | Upsert/remove subject attachments by id using `artifact_id`, subject identity, nullable `logical_name`, and the versioned JSON `metadata` envelope. |
| `notification_created` / `notification_updated` / `notification_deleted` | Add, replace, or remove project notifications by id, deduplicating against `projectNotifications` history. `read_at` is server-side read state set by `markNotificationsRead`; dismissing is GUI-local. See [Notifications](notifications.md). |

Channel payloads are snake_case. GraphQL fields are camelCase.
Default-client channel payloads include `schema_version: 1`; clients should
reject unknown versions as a binding/contract mismatch.

Session logs accept only normalized HarnessEventV1 JSON with `format: "harness"`
(the default). `logicalKey` remains nullable in GraphQL for existing daemon
operations declaring `$logicalKey: String`; ingestion validation requires a
non-null value equal to `harness:<event_id>`. The V1
envelope, matching identity, and usage counters consumed by Sacrum are validated
before persistence. Non-usage payloads and unused metadata remain opaque and
are stored unchanged, including future event types. This is a storage/accounting
boundary, not full validation of the producer's payload contract.

Events are immutable within a step execution. An identical byte-for-byte content
retry returns the original row, including its timestamps, and is not broadcast
again. A different payload for the same identity returns
`event_identity_conflict`; it does not replace the row. Clients key rows by `id`.

Only top-level `usage` events contribute to totals: `turn_delta` is summed once
per identity, and `session_snapshot` supplies context. Cached and reasoning
counters are subsets, not additions to input/output. For context, the highest
sequence per stream wins; the latest inserted winning stream wins across
streams. Full harness-log rescans remain intentional; incremental aggregation
is a separate optimization. Provider-format and no-key ingestion are rejected.


Standalone daemon reporting uses the same GraphQL mutations and response
shapes as account-authenticated clients. The request must include the daemon's
access token as `Authorization: Bearer <access_token>` and its
stable identity as `X-Daemon-ID: <daemon_id>`. The server resolves that
token to the owning account and uses the normal account GraphQL context,
so the same token can be used by the daemon's CLI during execution. Bootstrap
credentials remain exchange-only.

### Session-log item order

Every session log carries `item_started_at` (`itemStartedAt` in GraphQL): the
acceptance time of the first event of its item, with the same microsecond
precision as `inserted_at`. An item is scoped by step execution, `stream_id`
and item identity: a text item by `correlation.item_id`, a tool item by
`tool_call_id`, so its `tool_call`, `tool_output` and `file_change` events
share one start, while the same id on another stream is a different item. An
event outside any item, such as `usage`, a lifecycle event or a reasoning delta
without an item id, starts itself, so its `item_started_at` equals its
`inserted_at`.

The value is immutable. Deltas, superseded snapshots, terminal events,
redeliveries and the storing of open items at a stream end or status change
never move it, and the stored row keeps the value broadcast live. History
keeps only an item's final state, so its first event may be absent; ordering
items by `item_started_at`, then events by `inserted_at`, gives history the
same item order as the live view. Each event keeps its own `id`,
`inserted_at` and `sequence`.

Rows stored before this field existed have `item_started_at: null`; fall back
to `inserted_at`. A step whose ingestion restarts while an item has streamed
only deltas does not know that item's earlier start; its stored snapshot then
starts at its own acceptance time.

### Dispatch receipts and terminal acknowledgments

Sacrum commits a `started` execution and its TaskRun cursor together before
sending `run_step`. Delivery is at least once. After an authenticated join on
`daemon:<id>`, the daemon can receive the same execution ID and rendered
config again while the attempt awaits a receipt. A new execution ID identifies
a new attempt, including an intentional retry.

The daemon must durably record the execution ID before launching work, then
report `in_progress` with `updateStepExecution`. This status is Sacrum's
receipt. If it is lost, the daemon can acknowledge a repeated command using
its existing record. A daemon with a saved result should resend that result.
An external effect whose outcome is unknown requires reconciliation before
the daemon can safely repeat it.

Persist the terminal mutation until GraphQL acknowledges its execution ID
and disposition. If the response is lost, retry the same mutation, including
the original output. An identical result returns the committed execution.
A different terminal status or output returns a conflict and preserves the
first result. A structured result rejected by server validation is
acknowledged with the stored failed disposition. Replaying a result does
not advance the workflow a second time.

When reporting a failed attempt through `updateStepExecution`, the daemon can
set `context.failure_code` to describe whether the work can safely run again.

| Failure code | TaskRun behavior |
| --- | --- |
| `transient`, `rate_limited`, `unavailable` | Retry with capped exponential backoff and jitter, up to five total attempts for the current step visit. |
| Omitted (legacy reports) | Apply the same bounded retry budget. |
| `uncertain_outcome`, `timeout_after_submission` | Fail the run and record an uncertain disposition. Reconcile the external effect before replay. |
| Any other code, or a structured output rejected by Sacrum | Fail the run on this attempt and record a permanent disposition. |

`task_run_created` and `task_run_updated` payloads include:

```ts
type TaskRunChannelBase = {
  id: string;
  task_id: string;
  project_id: string;
  status: TaskRunStatus;
  started_at: string;
  ended_at: string | null;
  stop_requested_at: string | null;
  latest_step_execution_id: string | null;
  outcome_kind: string | null;
  outcome_context: Record<string, unknown> | null;
  parent_task_run_id: string | null;
  root_task_run_id: string | null;
  triggered_by_step_execution_id: string | null;
  inserted_at: string;
  updated_at: string;
};

type TaskRunChannelPayload = TaskRunChannelBase & {
  schema_version: 1;
  run_controls: {
    runnable: boolean;
    stoppable: boolean;
    disabled_reason_code: string | null;
    disabled_reason: string | null;
    active_run: TaskRunChannelBase | null;
  } | null;
};
```

For a stop boundary, the `task_run_updated` payload has `status: "stopped"`,
`outcome_kind: "run_boundary"`, and an `outcome_context` with the stop-step
reason and ID. Since the run is terminal, `run_controls.active_run` is null;
the later TaskRun creation supplies the new active run controls.

Task events carry the same control shape alongside the task row:

```ts
type TaskChannelPayload = {
  schema_version: 1;
  id: string;
  // ...the complete task projection...
  run_controls: {
    runnable: boolean;
    stoppable: boolean;
    disabled_reason_code: string | null;
    disabled_reason: string | null;
    active_run: TaskRunChannelBase | null;
  };
};
```

When applying `task_created` or `task_updated`, seed or replace the task row
and its controls from the payload. When applying `task_run_created` or
`task_run_updated`, replace those controls again with the TaskRun event's
`run_controls`. The server computes controls after commit from the task after
image, current active run, blockers, latest step execution, and
`TaskRegistry`; clients must not recompute the precedence rules or refetch
task detail for routine live events.

`task_run_step_changed` is an additive pipeline-oriented signal. It does not
replace `task_updated` or `task_run_updated`; clients still need those for full
task and run state. The payload shape is:

```ts
type TaskRunStepChangedPayload = {
  schema_version: 1;
  task_run_id: string;
  task_id: string;
  from_step_id: string | null;
  to_step_id: string | null;
  status: TaskRunStatus;
  level: "epic" | "ticket" | "task";
};
```

- `from_step_id` is the task's `current_step_id` before the transition.
- `to_step_id` is the task's new `current_step_id`, or `null` when the event
  fires at a run-end path (completion, retry exhaustion, stop) because the run
  is leaving active statuses.
- At root or child run start, the server emits `task_run_step_changed`
  immediately after `task_run_created` and before the first `task_run_updated`, with
  `from_step_id: null` and `to_step_id` set to the task's current step.
- `status` is the wire-form `TaskRun.status` after the transition.
- `level` mirrors `Task.level`, matching the per-level pipeline buckets.

`task_step_changed` is the parallel signal for manual moves (no TaskRun involved):

```ts
type TaskStepChangedPayload = {
  schema_version: 1;
  task_id: string;
  from_step_id: string | null;
  to_step_id: string | null;
  workflow_id: string;
  level: "epic" | "ticket" | "task";
};
```

- Fires from `assign_workflow` (initial assignment to a workflow's first step),
  `advance_to_step` (server-allowed step change), and `move_to_step` (step change
  requiring a transition edge).
- Only emitted when `from_step_id != to_step_id`. Idempotent re-assigns to the
  same step do not emit.
- `from_step_id` may be `null` for the first workflow assignment.
- Manual moves are blocked when an orchestrator is running for the task, so a
  client never receives both `task_run_step_changed` and `task_step_changed` for
  the same transition.

## Human Input

Clients may display a waiting human gate when:

- `TaskRun.status == "waiting"`
- the latest/current `StepExecution.status == "waiting"`
- the current or latest step has `stepType == "human_input"`

Recommended v1 behavior:

- Show the task, current step, execution ID, and run ID, plus the waiting execution's `config` (`HumanInputStepConfig`, version 2): the verbatim `role`, the rendered `question`, the `artifact` that resolves the gate, and the `outputSchema` the response must satisfy. Any of them may be null.
- Use `role` as the resolving agent's role (how to behave and what kind of decision this is); when it is null, fall back to the client's generic resolve-this-gate role. `role` is never rendered, so Liquid-looking text in it is literal.
- Present `question` as what must be answered and why. Each top-level `outputSchema` property's `description` is that field's question; ask them field by field. A rendered `question` can change between visits, but the schema shape does not.
- `instructions` was removed with config version 2; read `question` instead.
- Resolve the gate by attaching its `artifact` (see below).
- Allow Stop if `runControls.stoppable == true`.

To resolve the gate, call `createArtifact` with `subjectType: "step_execution"`, `subjectId` set to the waiting execution's ID, and `logicalName` set to the config's `artifact`. The artifact body must be JSON satisfying `outputSchema`; it becomes the execution's output and the same TaskRun resumes. The attach is rejected, and nothing is stored, with one GraphQL error per problem carrying a `code`:

| `code` | Meaning |
|--------|---------|
| `invalid_human_input_json` | The body is not JSON. |
| `invalid_human_input` | The body violates `outputSchema`; one error per violation, its message prefixed with the JSON path (for example `#/approved`). |
| `human_input_execution_not_waiting` | The execution already completed, was cancelled, or its run is no longer parked on it. Look up the run's current waiting execution instead. |

Artifacts with any other logical name, or attached to another subject such as the task, do not resolve the gate. Do not attempt to complete a waiting `human_input` execution with `updateStepExecution`; that bypass path is intentionally blocked.

### Drafts

A waiting gate whose `outputSchema` is *draftable* can be answered field by field. `HumanInputStepConfig.draftable` is true when `outputSchema` is an object whose top-level properties are each a string, number, integer or boolean (formats allowed), a string `enum`, or an array of string `enum` (multi-select). A gate without `outputSchema`, or with any nested object or free-form array property, is not draftable and keeps whole-artifact attach only.

The draft is durable: it lives on the waiting `StepExecution` (`draft`, `draftUpdatedAt`; also on `StepExecution.draft` and in the `step_execution_status_changed` WebSocket payload, which is also sent when only the draft changes). Sacrum decides what is missing and whether the draft is complete, so clients and the resolving agent never guess.

| Operation | Behavior |
|-----------|----------|
| `setHumanInputDraft(executionId, values)` | Merge-patch. Each key must be an `outputSchema` property and each value must satisfy that property's subschema; `null` removes the key. All or nothing: if any key fails, nothing is stored. |
| `humanInputDraft(executionId)` | Reads the draft. |
| `submitHumanInputDraft(executionId)` | Validates the whole draft (including cross-field rules), then resolves the gate exactly as attaching the artifact does: the draft is the body of the configured `artifact`, attached to the execution, and the same TaskRun resumes. |

Every operation returns `HumanInputDraft { executionId values missing invalid { path message } complete updatedAt }`. `missing` lists required properties not yet set. `invalid` lists values that violate the schema (JSON-pointer `path`). `complete` is true when nothing required is missing and the whole draft validates; optional properties never block completeness.

| `code` | Meaning |
|--------|---------|
| `human_input_execution_not_waiting` | The execution already completed, was cancelled, or its run is no longer parked on it. |
| `human_input_not_draftable` | The gate's `outputSchema` is not draftable. |
| `human_input_artifact_not_configured` | `submitHumanInputDraft` on a gate that names no `artifact`. |
| `unknown_draft_field` | A key is not an `outputSchema` property (error carries `fields`). |
| `invalid_human_input` | A value violates its property's schema; one error per violation, message prefixed with the JSON path (for example `/approved`). |
| `draft_incomplete` | `submitHumanInputDraft` with required properties unset (error carries `missing`). |

`set` and `submit` lock the execution row, so they cannot interleave with each other or with an artifact attach; a set after the gate resolved fails with `human_input_execution_not_waiting`. Whole-artifact attach keeps working for every gate and ignores the draft.

When a run loops back to a gate, the new execution's draft is seeded from the previous completed execution of the same step in the same TaskRun, keeping only the keys that still validate; the evaluator's reasons arrive in the handoff and the user revises instead of starting over. Executions already waiting before the draft columns existed start with an empty draft.

## CLI Guidance

Update CLI commands as follows:

- `list`: show a run state column from `runControls.activeRun.status`, not `Task.status`.
- `status` / `show`: show both workflow position and active run state.
- `start-taskrun`: call `runWorkflow(taskId)` to create/start a durable TaskRun.
- `stop-taskrun`: call `stopRun(taskRunId)` when an active run is known; otherwise call `stopRun(taskId)`.
- `trace`: use `taskRunTrace(rootTaskRunId)` for the selected `TaskRun` only.
- `logs`: prefer `StepExecution` and `SessionLog` data scoped by `TaskRun` when available.
- When `start-taskrun` reaches a stop boundary, report the new TaskRun ID and
  first dispatched step; do not present it as resuming the prior run.

Suggested CLI language:

```text
Task: abc123 Implement parser
Workflow: Coding / Review
Task status: ready (compat)
Run: executing taskRun=... latestStep=...
Controls: stoppable
```

For historical rows:

```text
Run history:
- completed  started=... ended=... outcome=completed
- failed     started=... ended=... outcome=retry_exhausted
- stopped    started=... ended=... outcome=null
```

## GUI Guidance

Represent TaskRun state as a first-class part of each task row:

- Primary task chip: title, level, priority, blockers.
- Workflow chip: current workflow/current step.
- Run chip: absent, queued, running, waiting, stopping, completed, failed, stopped.
- Controls: Run/Stop derived only from `runControls`.

Avoid showing `Task.status` as the main state chip. If it is still useful for debugging, label it as compatibility state.

For trace views, render TaskRuns as a tree keyed by `rootTaskRunId` and `parentTaskRunId`, with StepExecutions nested under the run that owns them.

## Acceptance Scenarios

Clients should pass these behavioral checks:

- A task with no active run and `runControls.runnable == true` shows Run enabled.
- A task with active `queued`, `executing`, or `waiting` run shows Stop enabled when `runControls.stoppable == true`.
- A `stopping` run disables Run and Stop.
- Terminal `stopped`, `completed`, and `failed` runs appear only in history unless they are the selected trace.
- A latest failed StepExecution does not make the task failed if the TaskRun is still active.
- A stopped run with `outcomeKind == "run_boundary"` remains visible in run
  history while Run stays enabled when the task is otherwise runnable.
- A waiting `human_input` run renders as a blocking gate resolved by attaching its configured artifact.
- WebSocket `task_run_updated` updates the row without requiring a full task refetch.

## Ticket placement and execution identity

Deploy the additive Sacrum migration and server before upgrading clients.
On `createTask` and `updateTask`, `pinnedLocationId` requests an enrolled
location owned by the caller. A null pin selects automatic placement.
Omitting the field on update preserves the request. The optional
`placementRequirements` list replaces the requested capability names when
provided. Use an empty list to clear it. Matching is opt-in per project.

### Capability-aware admission

Deploy the additive migration and Sacrum first. Existing projects default to
`requireCapabilities: false`, preserving the existing `requireLocations` policy.
They choose connected daemons in UUID order, after preferring those whose
[inference evidence](placement-contract.md#inference-evidence) covers the work.
After upgrading peers and reconciling checkouts,
set `requireCapabilities: true` with `updateProject`. This requires enabled,
fresh, ready membership even when `requireLocations` is false.

Send the OS and a capability snapshot on the authenticated daemon channel.
For example,

```json
{"version":1,"os":"macos","capabilities":{"tools":{"xcode":true},"providers":{"openai":true},"draining":false}}
```

Use lowercase names in the bounded boolean maps for tools, providers and
harnesses. Sacrum trims and lowercases them and rejects a report with blank or
colliding names. A supplied capability object replaces the previous snapshot.
An omitted object on heartbeat retains it. Set `draining` to true in the
snapshot to stop new dispatches. A location needs a live connection, an
online heartbeat and healthy capabilities. Missing or false readiness fails
closed. Use requirements such as `os:macos`, `tool:xcode`, `provider:openai`
or `harness:codex`. Plain names also match. Xcode requires macOS or Darwin
and a ready tool. A configured current-step provider is required automatically.

Project-wide needs, version ranges, alternatives and required repositories come
from the placement policy, which `requireCapabilities` enforces as well. See the
[placement contract](placement-contract.md#how-a-policy-is-enforced).

### Resource requests

`placementRequirements` also accepts amounts to reserve while a step runs:
`cpu_cores:4`, `memory_mib:8192`, `disk_mib:20480` and `accelerator:cuda:1`.
Amounts are positive integers and each resource may appear once. Anything else
under these names is rejected when the task is saved. Like capabilities, they
apply only when the project sets `requireCapabilities`.

A location's budget is its latest
[resource report](daemon-telemetry-contract.md#report-format), valid for 90
seconds. The execution pool compares the request with the budget minus active
reservations and reserves it together with the slot, in one step. Releasing the
slot or losing its owner returns the reservation once. A smaller or expired
budget blocks new work but never revokes a held reservation. Dispatch checks
again. If the reservations no longer fit, the run stays active without an
execution and the recovery scan retries it. Once the execution is committed, a
failed readiness check during delivery still fails the run, as for capabilities.
The exceptions are `missing_execution_profile`, `placement_policy_unmet` and
`dependency_inputs_unavailable`, which keep the execution `started` and send it once the machine qualifies.

Waiting requests are granted in order when they fit, so smaller requests can
overtake a large one and there is no bound on its wait. Reservations live in
memory. After a server restart they return as runs reacquire their slots.

Read `placementDecisions(taskId:)` to see where a task could go now.

```graphql
{
  placementDecisions(taskId: "...") {
    daemonId locationId reason unmet
    blockingSteps { taskId workflowName stepName harness provider model problem }
  }
}
```

Rows follow admission order and the first one with a null `reason` is chosen. An
assigned workspace owner is the only row, and a pin excludes other locations. A
location excluded by `requireLocations` alone is not listed. See
`Project.availability` for those. Reasons are `daemon_unavailable`,
`checkout_not_ready`, `location_offline`, `location_draining`,
`missing_capability`, `placement_policy_unmet`, `dependency_inputs_unavailable`,
`missing_execution_profile`, `location_degraded`,
`location_saturated`,
`resources_unknown` (no report in 90 seconds) and `insufficient_resources`.
`unmet` names the requirements or resources involved. The query reserves nothing.

`missing_execution_profile` means that the location reports which providers and
harnesses it can launch and none of the task's paths fits. `blockingSteps` names the
steps and is empty for every other reason. It can occur in every project, whatever
its placement flags. See
[Inference evidence](placement-contract.md#inference-evidence) for the rules.

### Why a run has not started

`admissionDiagnosis` on `TaskRun` and on history runs explains why an active run
was not admitted at its last check. It is stored on the run, so it exists before
the first step execution and survives a restart. It is null once placement
succeeds and for finished runs. A run that was placed but waits for a slot in the
execution pool has no diagnosis.

```graphql
{
  activeRun(taskId: "...") {
    admissionDiagnosis {
      code category automaticRetry nextAction blockerTaskIds recordedAt
      assignedDaemonId assignedLocationId
      expectedDaemonId expectedLocationId pinnedLocationId
      blockingSteps { taskId workflowName stepName harness provider model problem }
      unmet
    }
  }
}
```

| Category | Codes | Checked again |
| --- | --- | --- |
| `DEPENDENCY` | `blocked` | When the blockers complete |
| `OWNER_CONFLICT` | `child_daemon_conflict`, `pinned_location_conflict`, `workspace_locked`, `workspace_required`, `daemon_not_enrolled`, `daemon_not_found` | When an assignment, pin or enrollment changes, or on `runWorkflow` |
| `MISSING_EVIDENCE` | `checkout_not_ready`, `resources_unknown`, `missing_capability`, `placement_policy_unmet`, `dependency_inputs_unavailable`, `missing_execution_profile` | Every recovery scan |
| `HEALTH` | `daemon_unavailable`, `location_offline`, `location_draining`, `location_degraded` | Every recovery scan |
| `CAPACITY` | `location_saturated`, `insufficient_resources` | Every recovery scan |
| `INTERNAL` | Anything else | Every recovery scan |

Treat codes as open and use the category for control flow. `nextAction` is
display text. The assigned location comes from the task's workspace and the
expected one from the run's tree. A null expected daemon means any eligible
location will do, limited to the pin when there is one. `DEPENDENCY` names the
incomplete direct blockers and leaves the locations null, because placement has
not been checked. `unmet` lists what `placement_policy_unmet` or
[`dependency_inputs_unavailable`](placement-contract.md#dependency-inputs) found missing. For the other `MISSING_EVIDENCE` and
`CAPACITY` codes, read `placementDecisions`.

Repeating a check with the same result changes neither the run nor `recordedAt`
and logs nothing. `runWorkflow` on the task checks an active run once more and
returns the same run. It never creates a second execution. The check finishes
after the mutation returns, so read the diagnosis again.

An active run still locks its task's owner and pin. To resolve a conflict on a
child, call `stopRun` on the child's run, change the workspace or pin if needed,
then `runWorkflow` on the task. The waiting parent resumes when its children
complete, whichever run completes them.

Changes reach default clients as `task_run_updated` with a newer `updated_at`.
The event format is unchanged, so refetch the field through GraphQL. Deploy the
additive migration before the server. An older server ignores the column.

### Selection and rollback

Automatic selection prefers locations that can launch more of the task's steps, then
fewer occupied slots, breaking ties by daemon ID.
The execution pool serializes concurrent grants. A queue assignment does
not reserve capacity. Admission rechecks eligibility and delivery checks
readiness again without charging the granted slot twice.

To roll back, disable `requireCapabilities` and retain `requireLocations`
if membership must remain mandatory. Neither toggle moves workspaces or
releases held slots. Drain capability-dependent work before reverting to a
server that cannot enforce the policy. Keep the additive column installed.

### Workspace ownership

The request does not assign a workspace. Queueing preserves an existing
owner and applies the project readiness policy. A pin cannot fall back to
another location. To move, send `clearWorkspace: true` on `updateTask` with
the new pin (or null for automatic selection). This releases the assignment
and clears the stored path without deleting files. Supply any new path
separately. Active runs block owner and policy changes. Same-owner path
updates remain available.

Read `TaskRun.actualLocationId` and `actualDaemonId` for the attempt's
resolved identity. Root runs record it at assignment and children at
admission. Unknown historical identities and unbound locations are null.
The legacy `workspace` field still describes the current task workspace.

For application rollback, pause new placement requests and drain opted-in
runs before reverting the server. Leave the columns installed. An older
server preserves stored fields but cannot enforce pins or record new
snapshots. Reverting the migration discards requests and execution identities.

### Observing runs from another location

Deploy Sacrum first. Join the authorized `project:<project_id>` channel
with `{"run_projection":2}` to opt in. Only `task_created`, `task_updated`,
`task_run_created` and `task_run_updated` change to `schema_version: 2`.
They carry one additional `placement` object, null if the row disappeared.
Task events include `pinned_location_id` and `placement_requirements`.
Run events also include `actual_location_id`, `actual_daemon_id` and
`checkout`. Placement is read at delivery. The request belongs to the
current task, while actual IDs belong to the attempt. All other events,
including logs and artifact links, retain their existing formats.

After joining, buffer events and reload the visible pages from the start.

```graphql
query Observe($project: Uuid4!, $run: Uuid4!) {
  projectRunHistory(projectId: $project, includeCompleted: true) {
    entries {
      task { id }
      request { pinnedLocationId placementRequirements }
      taskRun { id updatedAt status actualLocationId actualDaemonId }
      checkout { locationId enabled generation ready revision sequence reportedAt }
    }
    hasMore
  }
  taskRun(id: $run) {
    id status updatedAt
    artifactLinks { id artifactId subjectType subjectId logicalName }
  }
}
```

Checkout describes the current report for the actual location, falling
back to the current pin only when the actual location is unknown. A missing
membership returns null. Never infer historical placement from the pin.
The channel uses the same checkout fields in snake case. Check enabled
state and report age (five-minute freshness window). Refresh
`Project.locations` for independent report changes between run events.
Compare sequence numbers only within a generation.

Reload execution and log pages as described above. Replace the run's
attachment set, including step links, and fetch artifact bodies by ID on
demand. Merge buffered updates by row ID, ignoring older versions. For
ambiguous ordering or a concurrent delete, refetch the affected snapshot.
Use the session-log item rules above for transient deltas. There is no
replay offset or exactly-once transport guarantee. Keep pagination cursors
from fetched pages separate from the live cache.

To roll back, rejoin without the option and omit the new GraphQL fields
before reverting Sacrum. An older server may return version 1 even when
the option was sent. No data migration or local checkout is required.

### Distributed tickets

Deploy the additive migration and compatible Sacrum workers everywhere before
upgrading Vertebrae. `SACRUM_DISTRIBUTED_TICKETS` is read when a worker starts
and decides the policy of execution trees created from then on.

| Value | New trees |
| --- | --- |
| unset or `true` | Distributed tickets |
| `false` or anything else, including an empty string | Root affinity |

Each root records the setting at creation. Recovered trees and later children of
those trees keep that policy and their recorded daemons across upgrades and
configuration changes.

In a distributed tree, a ticket directly under an epic uses its assigned workspace
or the existing pin and automatic selection rules. Other children inherit their
parent run's daemon. A conflicting assignment fails admission. No path is
copied from another task. The root limit spans locations and each daemon's
budget applies only to its own work. Command and cancellation payloads are
unchanged.

A ticket that depends on another one starts only where it can access that work. Without
published commits this is the machine that did it. See
[Dependency inputs](placement-contract.md#dependency-inputs).

Releases before this default treated an unset variable as root affinity. Before
upgrading from one,

1. Keep `SACRUM_DISTRIBUTED_TICKETS=false` on every worker while any worker runs
   a release without tree policy. Such a worker cannot own a ticket placed away
   from its root.
2. Keep it until every worker runs a release with dependency inputs. An earlier one
   starts a dependent on any machine, without the unpublished work it needs.
3. Run `dependent_ticket_placement_test.exs`, `default_ticket_placement_test.exs` and
   `scripts/rehearse` on the release, and the Vertebrae fleet validation with the clients
   you deploy. Do not enable the default if any of them fails.
4. Review tickets that depend on each other across machines. Declare dependencies that
   only order work as `CONTROL`. Older daemons prove only the commit they have checked out.
5. Check that the migration is installed, then remove the variable or set it to
   `true` and restart all workers. Trees that already exist stay where they are.

Before downgrade, set `SACRUM_DISTRIBUTED_TICKETS=false` and restart all workers
on compatible code. Removing the variable leaves distributed admissions on. Allow in-flight admissions to finish. Run the following on each running release
against the shared database.

```sh
bin/sacrum rpc ':ok = Sacrum.Repo.TaskRuns.check_placement_downgrade()'
```

A failed match blocks rollback. For `:distributed_admissions_enabled`, check
the worker configuration. For `:distributed_runs_active`, keep compatible
workers until all distributed runs, including queued, waiting and stopping
descendants, have drained. Repeat the check before reverting the application.
Leave the column installed so older workers create root-affinity trees.

Running legacy trees do not block a downgrade. An older server finishes them
with the same executions and credentials. It cannot resolve the owner of a
ticket placed away from its root. The daemon's result is stored but the run
stays active until a compatible release returns, which then finishes it.

A downgrade replaces the application only. Rolling back the schema is a
separate, lossy operation that a downgrade never needs. With all workers
stopped,

```sh
SACRUM_DISTRIBUTED_TICKETS=false bin/sacrum eval 'Sacrum.Release.rollback(Sacrum.Repo, 20261230190053)'
```

raises and changes nothing while the check above fails, for that version and
any earlier one. Without the variable the command itself is refused with
`distributed_admissions_enabled`. The check covers only the environment of the process running
it and cannot see a worker that is still admitting. `mix ecto.rollback` has no
such guard and is for development. Once drained, rolling back past the location
migrations keeps every older column but permanently discards

- `actualDaemonId` and `actualLocationId` of finished runs
- superseded artifact revisions and the producer of the current one
- location bindings, memberships, checkout inventories and source revisions

Migrating up again restores the columns, not their contents.
[Upgrade and downgrade rehearsal](testing.md#upgrade-and-downgrade-rehearsal)
exercises this boundary.

## Remote workspace reads v1

Deploy Sacrum first. Reads default to off. Enable with
`SACRUM_WORKSPACE_READS=true` at startup. Each daemon must also advertise
`workspace_read_version: 1` in its authenticated `daemon:<id>` join payload
on every connection. Missing or unknown versions leave ordinary dispatch
unchanged. This is independent of scheduler activation. Reads require an
enabled project membership and the resolved task workspace owner, even
when legacy scheduling is allowed. A preference or historical run is
insufficient.

On a user socket join `workspace_read:<fresh UUID>` for each concurrent read.
Push `read` with a reply reference and exactly these fields:

```json
{"version":1,"project_id":"<uuid>","task_id":"<uuid>","location_id":"<uuid>","operation":"changes"}
```

The other operation is `conversation`. Both are task-scoped. Leave the channel
to cancel. Use a client reply timeout longer than the server's 10 seconds.
The server closes the channel after completing a pending read. Retry only
with a new read. No request survives disconnect or transfers to another peer.

The registered daemon receives a private `workspace_read` push containing
those fields plus `request_id`, `user_id`, `daemon_id` and the project
membership `generation` (all UUIDs). The core must check its local binding
and generation, resolve the task locally, enforce change_scope and reject
missing or ambiguous bindings. Never use a default checkout. No path,
command or credential is supplied. Reply on the same daemon channel with
`workspace_read_result`:

```json
{"version":1,"request_id":"<request UUID>","data":{}}
```

The data object belongs to the companion client protocol. Sacrum forwards
it only to the requesting user as an OK reply with a single `data` field
after rechecking access. A daemon acknowledgement means receipt only.
Unknown or completed IDs receive `unknown_request`. User errors include
`unavailable` and `timeout`. Treat channel loss as a failed read.
Stop work on `workspace_read_cancel` (version and request_id) or disconnect.

For rollback disable the flag and restart Sacrum. No migration or durable
read queue is involved. Live runtime deactivation is checked before delivery
and at 500 ms intervals while pending. Connected peers receive cancellation
for outstanding reads. Discard late responses and never substitute local data.
