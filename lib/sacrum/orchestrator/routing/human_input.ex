defmodule Sacrum.Orchestrator.Routing.HumanInput do
  @moduledoc """
  Handles generic human-response workflow steps.

  A `human_input` step parks the active TaskRun with a waiting StepExecution
  whose config holds the step config with its `question` rendered. The
  response is supplied later through `resume/3`, or by attaching the config's
  `artifact` to that StepExecution. The response is validated
  against that config's `output_schema`, stored on that StepExecution, and then
  the same TaskRun is scheduled to continue through the normal workflow
  transition path.
  """

  import Ecto.Query

  require Logger

  alias Ecto.Multi

  alias Sacrum.Orchestrator.{
    ExecutionConfig,
    ExecutionHistory,
    FSMData,
    OutputValidator,
    PromptContext,
    Scheduler
  }

  alias Sacrum.Orchestrator.Routing.HumanInput.Draft
  alias Sacrum.Orchestrator.TaskRuns.{Lookup, StateTransitions}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.HumanInput, as: GateConfig
  alias Sacrum.Repo.Tasks
  alias Sacrum.Tasks.Status

  @dialyzer {:no_opaque, resume: 3, commit_waiting_state: 6}

  @type resume_result :: {:ok, StepExecution.t()} | {:error, term()}

  @spec handle_entry(FSMData.t(), Task.t(), WorkflowStep.t()) ::
          {:parked | :stale_cursor | :error, FSMData.t(), [{:release_slot, term()}]}
  def handle_entry(%FSMData{} = data, %Task{} = task, %WorkflowStep{} = step) do
    task_id = task.id
    effects = if data.slot_id, do: [{:release_slot, data.slot_id}], else: []

    with {:ok, task_run} <-
           Lookup.fetch_for_task(data.user_id, data.project_id, task.id, data.task_run_id),
         {:ok, config} <- render_config(data, task, step, task_run),
         draft = load_seeded_draft(config, task_run.id, step.id),
         {:ok, %{execution: execution}} <-
           commit_waiting_state(data, task, step, task_run, config, draft) do
      Logger.info(
        "[TaskOrchestrator:#{task_id}] Entered human_input step=#{step.id} execution=#{execution.id}"
      )

      {:parked,
       %{
         data
         | current_execution_id: execution.id,
           slot_id: nil,
           pending_handoff: nil,
           pending_session: nil
       }, effects}
    else
      {:error, :stale_cursor} ->
        {:stale_cursor, %{data | slot_id: nil}, effects}

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Failed to enter human_input: #{inspect(reason)}"
        )

        {:error, %{data | slot_id: nil}, effects}
    end
  end

  @spec resume(binary(), binary(), term()) :: resume_result()
  def resume(user_id, execution_id, output)
      when is_binary(user_id) and is_binary(execution_id) do
    case Multi.new()
         |> append_completion_multi(user_id, execution_id, {:response, output})
         |> Repo.transaction() do
      {:ok, %{completion: %{execution: execution} = completion}} ->
        schedule_resumed_run(completion)
        {:ok, execution}

      {:error, _, reason, _} ->
        {:error, reason}
    end
  end

  @type completion_input ::
          :draft
          | {:response, term()}
          | {:artifact, binary(), String.t(), String.t()}

  @doc "Locks the run and its execution once, then atomically consumes a waiting response."
  @spec append_completion_multi(Multi.t(), binary(), binary(), completion_input()) :: Multi.t()
  def append_completion_multi(multi, user_id, execution_id, input) do
    multi
    |> Multi.run(:locked_gate, fn _, _ -> lock_gate(user_id, execution_id, input) end)
    |> Multi.run(:completion, fn repo, %{locked_gate: execution} ->
      complete_locked(repo, execution, input)
    end)
  end

  @doc "Locks an owned gate for mutation and checks both waiting cursors."
  @spec fetch_locked_waiting(binary(), binary()) :: {:ok, StepExecution.t()} | {:error, atom()}
  def fetch_locked_waiting(user_id, execution_id) do
    with {:ok, execution} <- lock_gate(user_id, execution_id, :draft),
         :ok <- ensure_awaiting_response(execution) do
      {:ok, execution}
    end
  end

  defp lock_gate(user_id, execution_id, {:artifact, project_id, name, _body}) do
    query =
      from(e in StepExecution,
        where: e.id == ^execution_id and e.user_id == ^user_id and e.project_id == ^project_id,
        where: e.step_type == :human_input
      )

    case Repo.StepExecutions.lock_with_task_run(query) do
      %StepExecution{config: %GateConfig{artifact: ^name}} = execution -> {:ok, execution}
      _ -> {:ok, nil}
    end
  end

  defp lock_gate(user_id, execution_id, _input) do
    query = from(e in StepExecution, where: e.id == ^execution_id and e.user_id == ^user_id)

    case Repo.StepExecutions.lock_with_task_run(query) do
      nil -> {:error, :not_found}
      %StepExecution{step_type: :human_input} = execution -> {:ok, execution}
      %StepExecution{} -> {:error, :not_human_input_execution}
    end
  end

  # A project artifact may attach to an execution without resolving a gate.
  defp complete_locked(_repo, nil, {:artifact, _, _, _}), do: {:ok, nil}

  defp complete_locked(repo, execution, input) do
    with :ok <- ensure_awaiting_response(execution),
         {:ok, body} <- validated_body(execution, input),
         {:ok, completed} <-
           repo.update(
             StepExecution.update_changeset(execution, %{status: "completed", output: body})
           ),
         {:ok, queued} <-
           repo.update(StateTransitions.queued_changeset(execution.task_run, execution.id)) do
      {:ok, %{execution: completed, task_run: queued}}
    end
  end

  # Direct callers may supply atom keys and other Jason-encodable Elixir terms.
  # Validate the normalized JSON value and retain its original encoding.
  defp validated_body(execution, {:response, output}) do
    with {:ok, body} <- Jason.encode(output),
         {:ok, value} <- Jason.decode(body),
         :ok <- validate(value, WorkflowStep.output_schema(execution)) do
      {:ok, body}
    else
      {:error, {:invalid_human_input, _}} = error -> error
      {:error, reason} -> {:error, {:invalid_json_compatible_output, reason}}
    end
  end

  defp validated_body(execution, input) do
    with {:ok, value} <- response_value(execution, input),
         :ok <- validate(value, WorkflowStep.output_schema(execution)) do
      Jason.encode(value)
    end
  end

  defp response_value(execution, :draft), do: Draft.submission(execution)
  defp response_value(_, {:artifact, _, _, body}), do: decode_body(body)

  defp decode_body(body) do
    case Jason.decode(body) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, {:invalid_human_input_json, reason}}
    end
  end

  defp validate(value, schema) do
    case OutputValidator.validate_output(value, schema) do
      :ok ->
        :ok

      {:error, {:validation_failed, errors}} ->
        {:error,
         {:invalid_human_input,
          {:validation_failed, Enum.map(errors, &OutputValidator.format_error/1)}}}

      {:error, reason} ->
        {:error, {:invalid_human_input, reason}}
    end
  end

  @doc "Schedules a committed response. A scheduling failure leaves the run durably queued."
  @spec schedule_resumed_run(map()) :: :ok
  def schedule_resumed_run(%{execution: execution, task_run: task_run}) do
    case Scheduler.schedule_task_run(execution.task_id, task_run.id) do
      :ok ->
        :ok

      {:error, :orchestrator_already_running} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to schedule queued human_input run=#{task_run.id}: #{inspect(reason)}"
        )
    end
  end

  @doc """
  Checks that the run is still parked on `execution` (its `task_run` loaded):
  a stopped run cancels it, and a completed one has already consumed a
  response.
  """
  @spec ensure_awaiting_response(StepExecution.t()) ::
          :ok | {:error, :human_input_execution_not_waiting}
  def ensure_awaiting_response(%StepExecution{
        id: id,
        status: "waiting",
        task_run: %TaskRun{status: :waiting, latest_step_execution_id: id}
      }),
      do: :ok

  def ensure_awaiting_response(%StepExecution{}),
    do: {:error, :human_input_execution_not_waiting}

  # Renders the step config with the same context as an llm_inference prompt,
  # plus the current-inclusive visit count of this step.
  @spec render_config(FSMData.t(), Task.t(), WorkflowStep.t(), TaskRun.t()) ::
          {:ok, Config.t()} | {:error, term()}
  defp render_config(data, task, step, task_run) do
    task = Tasks.preload_for_rendering(task)

    execution = %StepExecution{
      task_id: task.id,
      task_run_id: task_run.id,
      step_id: step.id,
      step_name: step.name,
      step_type: step.step_type,
      handoff: data.pending_handoff
    }

    execution_data = ExecutionHistory.build_execution_data(task, execution, task_run)

    context =
      task
      |> PromptContext.build_context(execution_data, step, task_run)
      |> put_in(["execution", "step_visit_count"], visit_count(task, step))

    with {:error, reason} <- ExecutionConfig.render(step, context) do
      {:error, {:config_render_failed, reason}}
    end
  end

  # Completed visits of this step by the task, plus the one being entered.
  @spec visit_count(Task.t(), WorkflowStep.t()) :: pos_integer()
  defp visit_count(task, step) do
    Repo.aggregate(Repo.StepExecutions.completed_visits(task, step.id), :count) + 1
  end

  defp commit_waiting_state(data, task, step, snapshot, config, draft) do
    Multi.new()
    |> Multi.run(:locked_run, fn _, _ -> lock_entry_cursor(snapshot) end)
    |> Multi.insert(:execution, fn %{locked_run: run} ->
      changeset =
        data
        |> waiting_execution_changeset(task, step, run)
        |> StepExecution.put_config(config)

      if map_size(draft) == 0, do: changeset, else: StepExecution.put_draft(changeset, draft)
    end)
    |> Multi.update(:task_run, fn %{locked_run: run, execution: execution} ->
      StateTransitions.waiting_changeset(run, execution.id)
    end)
    |> Multi.update(:task, Status.changeset(task))
    |> Repo.transaction()
    |> case do
      {:ok, changes} -> {:ok, changes}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  # Config and seed were prepared against this cursor before taking the lock.
  defp lock_entry_cursor(%TaskRun{id: id, status: status, latest_step_execution_id: cursor}) do
    case Lookup.fetch_locked(id) do
      {:ok, %TaskRun{status: ^status, latest_step_execution_id: ^cursor} = run} -> {:ok, run}
      {:ok, _advanced} -> {:error, :stale_cursor}
      {:error, _} = error -> error
    end
  end

  defp load_seeded_draft(config, run_id, step_id) do
    if GateConfig.draftable?(config) do
      previous_output =
        Repo.one(
          from(e in StepExecution,
            where: e.task_run_id == ^run_id and e.step_id == ^step_id and e.status == "completed",
            order_by: [desc: e.inserted_at, desc: e.id],
            limit: 1,
            select: e.output
          )
        )

      Draft.seed(config, previous_output)
    else
      %{}
    end
  end

  @spec waiting_execution_changeset(
          FSMData.t(),
          Task.t(),
          WorkflowStep.t(),
          TaskRun.t()
        ) :: Ecto.Changeset.t()
  defp waiting_execution_changeset(data, task, step, task_run) do
    attrs =
      maybe_put_handoff(
        %{
          task_id: task.id,
          task_run_id: task_run.id,
          workflow_id: task.workflow_id,
          step_id: step.id,
          step_name: step.name,
          step_type: step.step_type,
          status: "waiting"
        },
        data.pending_handoff
      )

    StepExecution.create_changeset(
      %StepExecution{user_id: data.user_id, project_id: data.project_id},
      attrs
    )
  end

  defp maybe_put_handoff(attrs, handoff) when is_map(handoff),
    do: Map.put(attrs, :handoff, handoff)

  defp maybe_put_handoff(attrs, _handoff), do: attrs
end
