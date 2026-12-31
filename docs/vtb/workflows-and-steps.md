# Workflows and Steps

Tasks don't have a standalone status. A task's position is defined by its **workflow** and **step** within that workflow.

## Creating Workflows

```bash
# Basic with inline steps
vtb workflow add "Implementation" --step Coding:sonnet --step Testing:haiku --step Docs:haiku

# With description and options
vtb workflow add "Code Review" -d "Review and approval" \
  --step Review:sonnet --step Approved:haiku \
  --kanban-column "In Review"

# Mark as default for new tasks
vtb workflow add "Standard" --step Backlog:sonnet --step Done:haiku --default
```

## Managing Workflows

```bash
vtb workflow list
vtb workflow show <id>
vtb workflow update <id> --name "Dev"
vtb workflow update <id> --kanban-column "Active"
vtb workflow update <id> --default
vtb workflow delete <id>                      # No assigned tasks allowed
vtb workflow assign <task-id> <workflow-id>   # Starts at first step
vtb workflow unassign <task-id>
```

## Managing Steps

```bash
# Add steps to a workflow
vtb step add "Testing" -w <wf-id> --goal "Verify implementation" --model sonnet --order 1
vtb step add "Approved" -w <wf-id> --final
vtb step add "Needs Work" -w <wf-id> --transition-to <step-id>

# With prompt and agent config (prompt is a Liquid template — see "Prompt Templates" below)
vtb step add "Coding" -w <wf-id> \
  --prompt "Implement {{ task.id }}: {{ task.title }}" \
  --agent-config '{"model":"opus","max_budget_usd":5.0}'

# With agents and skills
vtb step add "Review" -w <wf-id> --agent .claude/agents/reviewer.md --skill review

# Step types: execute (default), evaluate, route, wait_children, human_input, stop
vtb step add "Evaluate" -w <wf-id> --step-type evaluate \
  --output-schema '{"type":"object","required":["passed"],"properties":{"passed":{"type":"boolean"}}}'

# A stop boundary ends the current TaskRun without completing the task
vtb step add "Next iteration" -w <wf-id> --step-type stop

# List, show, update, delete
vtb step list <wf-id>
vtb step show <id>
vtb step update <id> --name "New Name"
vtb step delete <id>
```

## Step Properties

| Property | Description |
|----------|-------------|
| `name` | Step name (e.g., "backlog", "coding", "review") |
| `order` | Execution order (lower = first, 0-indexed) |
| `final` | Marks workflow as complete when reached |
| `goal` | What this step accomplishes |
| `prompt` | Liquid template for the executing agent (see "Prompt Templates" below) |
| `model` | AI model shortcut (sonnet, haiku, opus) |
| `agent-config` | Full LLM config JSON |
| `agents` | Agent file paths |
| `skills` | Slash commands available during this step |
| `transition-to` | Restrict which steps can follow |
| `step-type` | `execute`, `evaluate`, `route`, `wait_children`, `human_input`, or `stop` |
| `output-schema` | JSON Schema for structured output |
| `persistence-options` | JSON configuration for orchestrator-owned persistence of structured output |

To attach a step's structured result to the current task automatically, set
both `output_schema` and the following step configuration:

```json
{
  "artifact": {
    "logical_name": "evaluation_result"
  }
}
```

The orchestrator decodes and validates the completed output, serializes it as
canonical JSON, and attaches one `.json` artifact to the task under the
configured logical name before advancing the workflow. If the task already has
an artifact with that logical name, the artifact keeps its ID and moves to a new
revision that records the producing execution. The version it replaces stays in
the artifact's history. Persisting the same execution twice adds nothing, and
the task's logical name always resolves to the latest revision. Persistence configuration is separate from the daemon's prompt and
`agent_config`; the daemon only produces the structured output.

Artifact persistence is supported for `execute`, `evaluate`, `route`,
`wait_children`, and `human_input` steps. `wait_children` persists its
machine-readable child-state snapshot, and `human_input` persists the
validated response. It is rejected for `finish` and `stop` steps because those
steps do not produce a structured output execution.

## Step Types

| Type | Description |
|------|-------------|
| `execute` | Default. Runs the step's prompt and produces output. |
| `evaluate` | Assesses output of a previous step. Emits structured JSON matching `output_schema`. |
| `route` | Local deterministic decision step. Requires a valid `route_config`; evaluates the preceding step output and task context to choose a declared intra- or inter-workflow transition, with an optional handoff. It does not run a prompt on a daemon. |
| `wait_children` | Persists a child-state JSON snapshot on `StepExecution.output`; parks the parent while incomplete direct children execute, or advances immediately when there are no unfinished direct children. |
| `human_input` | Parks the run for generic human response. Optional config: `role` (how the resolving agent should act and what kind of decision this is; stored verbatim, never rendered), `question` (Liquid template framing what must be answered and why, rendered onto the waiting execution with the prompt context, e.g. `{{ steps.plan.output.open_question }}`, `execution.handoff` and `execution.step_visit_count`), `artifact` (logical name of the artifact that resolves the gate) and `output_schema` (the response must satisfy it; each top-level property's `description` is that field's question). `instructions` is rejected; use `role` and `question`. Respond with `vtb artifact add` on the waiting step execution, using the `artifact` name as the logical name and a JSON body; a non-JSON or non-conforming body is rejected with the errors and not stored. The response is stored on the step execution, and then the same run resumes. |
| `stop` | Ends the current TaskRun at a run boundary without completing the task. The next workflow run advances through its single outgoing transition before dispatching the next executable step. It is never sent to the daemon. |

Stop steps must have exactly one outgoing transition. Configure the transition
when authoring the workflow; a missing or ambiguous destination is rejected by
the API and cannot be used as a run boundary.

A route step's `config` holds only `route_config`. A route may be saved
without one while it is being authored, but graph validation rejects an
unconfigured route, so it cannot run until a valid `route_config` is saved.

## Prompt Templates

Step prompts are **Liquid templates** rendered by Sacrum before dispatch to the daemon. Use `{{ ... }}` for variable interpolation and `{% ... %}` for control flow.

### Available Context

#### `task.*` — task-level data

| Field | Type | Description |
|-------|------|-------------|
| `task.id` | string | Task UUID |
| `task.title` | string | Task title |
| `task.description` | string | Free-form description |
| `task.level` | string | `epic`, `ticket`, or `task` |
| `task.tags` | list | Tag strings |
| `task.code_refs` | list | Each: `{ path, line_start, line_end, name, description }` |

Section content is exposed as **lists** keyed by the section type (plural):

| Field | Source section type |
|-------|---------------------|
| `task.goals` | `goal` |
| `task.context` | `context` |
| `task.current_behavior` | `current_behavior` |
| `task.desired_behavior` | `desired_behavior` |
| `task.testing_criteria` | `testing_criterion` |
| `task.constraints` | `constraint` |
| `task.anti_patterns` | `anti_pattern` |
| `task.checklist_items` | `checklist_item` |
| `task.assumptions` | `assumptions` |
| `task.failure_tests` | `failure_test` |

Each list contains the raw section content strings in ordinal order. **Lists are nil/empty when no sections of that type exist** — always guard before printing (see "Nil safety" below).

#### `execution.*` — current execution context

| Field | Description |
|-------|-------------|
| `execution.previous_output` | Output of the latest completed execution in this TaskRun, excluding the current execution. Empty in prompt interpolation until a step completes. |
| `execution.handoff` | Map carried over from the previous workflow's route step (e.g. `{ feedback, pr_url, branch, needs_human, note, source_workflow }`). Nil if there is no inbound handoff. |
| `execution.retry_count` | Times this step has retried in the current execution. |
| `execution.run_count` | Sum of completed and failed executions of this step in this TaskRun. |
| `execution.completed_count` | Times this step has completed successfully in this TaskRun. |
| `execution.failed_count` | Times this step has failed in this TaskRun. |
| `execution.duration_ms` | Elapsed time of the current execution. |
| `execution.history` | Up to 100 prior executions in this TaskRun, nearest first: `{ step_name, status, output, duration_ms }`. |

For `wait_children` steps, the backend writes a structured
`wait_children_status` snapshot to `StepExecution.output`. The immediately
following evaluate step can read it through `execution.previous_output` instead
of rediscovering child state from prose. The snapshot includes parent identity,
direct children, recursive descendants, and counts for done, in-flight, blocked,
and parked children. At entry, `handoff.child_ids` and the snapshot’s `direct_children` list contain direct children that are unfinished at that visit. Wake-up and recovery use the recorded IDs. On completion, the snapshot reports the outcome for those direct children. Both snapshots include outstanding descendants under the selected children.

#### `workflow.*` — current workflow + step metadata

| Field | Description |
|-------|-------------|
| `workflow.name` | Workflow name |
| `workflow.current_step` | Current step name |
| `workflow.current_step_goal` | Current step's `goal` field |
| `workflow.step_count`, `workflow.total_steps` | Total steps in the workflow |
| `workflow.output_schema` | The current step's `output_schema` JSON, if defined. Nil otherwise. |

### Template errors

An invalid prompt or human-input question fails config rendering before dispatch. The diagnostic identifies the workflow step, config field, and whether parsing or rendering failed. Unknown Liquid filters produce a rendering error. Missing variables still render as empty text.

### Nil safety

Liquid does not error on nil access, but it will render the literal string `""` (or section labels with no content). **Always guard before printing**:

```liquid
{# Lists — guard with size check #}
{% if task.testing_criteria and task.testing_criteria.size > 0 %}Testing criteria:
{% for t in task.testing_criteria %}- {{ t }}
{% endfor %}{% endif %}

{# Scalars — simple presence check #}
{% if task.description %}Description: {{ task.description }}
{% endif %}

{# Nested — chain `and` to short-circuit before access #}
{% if execution.handoff and execution.handoff.feedback %}
Prior feedback: {{ execution.handoff.feedback }}
{% endif %}

{# Optional schema — only print when present #}
{% if workflow.output_schema %}Output JSON matching:
{{ workflow.output_schema }}{% endif %}
```

Without the guards, the prompt will render bare section headers with empty bodies — confusing the agent and wasting tokens.

### Reading prior step output

Inside a workflow, daemon-backed steps see the previous step's output via
`execution.previous_output`. For an `evaluate` step that consumes structured
output, treat it as a string and let the model parse it:

```liquid
{% if execution.previous_output %}Input:
{{ execution.previous_output }}
{% endif %}
```

For deeper history, an evaluate prompt can iterate `execution.history`:

```liquid
{% for h in execution.history %}{% if h.step_name == "pr" %}PR: {{ h.output }}{% endif %}{% endfor %}
```

### Reading inbound handoff (cross-workflow)

When a previous workflow's route step transitioned here with a handoff payload, it is available as `execution.handoff`:

```liquid
{% if execution.handoff and execution.handoff.pr_url %}
Reviewing PR {{ execution.handoff.pr_url }} on branch {{ execution.handoff.branch }}.
{% endif %}

{% if execution.handoff and execution.handoff.feedback %}
A previous attempt was rejected. Address this first:
{{ execution.handoff.feedback }}
{% endif %}
```

### Telling evaluate steps to emit schema-conforming JSON

Evaluate steps can emit JSON matching their `output_schema`. Include this
directive in the prompt so the model knows what shape to produce. Route steps
are evaluated locally from `route_config` and do not emit model output.

```liquid
{% if workflow.output_schema %}Output JSON matching:
{{ workflow.output_schema }}{% endif %}
```

All providers must use valid JSON Schema. Steps configured with
`agent_config.provider` set to `openai` or `codex` and `harness` set to `codex`
additionally require Codex-strict schemas: explicit string `type` values, no
`const`, no nullable type arrays, exact object `required` keys,
`additionalProperties: false`, and schema-object array `items`.
When `agent_config.provider` is `anthropic` or `claude` and `harness` is
`claude`, schemas must not use `format: uuid`, which prevents Claude
StructuredOutput from registering its tool.

To give an `llm_inference` step specific MCP servers, list them in
`agent_config.mcp_config`, either as inline MCP JSON objects or as absolute
daemon-local paths. Set `strict_mcp_config: true` to ignore ambient MCP config,
and restrict tools with `allowed_tools` (`mcp__<server>__<tool>`). Credentials
in inline MCP JSON must be `${ENV_VAR}` references. See
[LLM MCP Config](../llm-mcp-config.md).

Without this, the model will return prose — and downstream steps will get `execution.previous_output` as unparseable text.
