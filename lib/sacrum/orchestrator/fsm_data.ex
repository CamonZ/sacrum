defmodule Sacrum.Orchestrator.FSMData do
  @moduledoc """
  Struct holding the TaskOrchestrator FSM's working data. Defined as a struct
  (not a plain map) so dialyzer can verify `%{data | key: value}` updates
  across the modules that participate in the FSM.
  """

  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, Workflow, WorkflowStep}

  alias Sacrum.Routing.SessionDirective

  @enforce_keys [:user_id, :task, :project_id]
  defstruct [
    :user_id,
    :task,
    :task_run,
    :task_run_id,
    :concurrency_scope,
    :daemon_id,
    :daemon_max_concurrency,
    :project_id,
    :workflow,
    :current_execution_id,
    :current_execution,
    :slot_id,
    :slot_request,
    :subscription,
    :failure,
    :pending_handoff,
    :pending_session,
    steps: %{},
    transitions: %{},
    transition_sessions: %{}
  ]

  @type t :: %__MODULE__{
          user_id: binary(),
          task: Task.t(),
          task_run: TaskRun.t() | nil,
          task_run_id: binary() | nil,
          concurrency_scope:
            %{
              optional(:task_group_id) => binary() | nil,
              id: binary(),
              max_concurrency: pos_integer() | nil
            }
            | nil,
          daemon_id: binary() | nil,
          daemon_max_concurrency: pos_integer() | nil,
          project_id: binary(),
          workflow: Workflow.t() | nil,
          steps: %{optional(binary()) => WorkflowStep.t()},
          transitions: %{optional(binary()) => [binary()]},
          transition_sessions: %{optional({binary(), binary()}) => SessionDirective.resolved()},
          current_execution_id: binary() | nil,
          current_execution: StepExecution.t() | nil,
          slot_request: reference() | nil,
          subscription: binary() | nil,
          failure: term(),
          slot_id: integer() | nil,
          pending_handoff: map() | nil,
          pending_session: SessionDirective.resolved() | nil
        }
end
