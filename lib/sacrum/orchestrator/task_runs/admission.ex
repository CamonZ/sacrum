defmodule Sacrum.Orchestrator.TaskRuns.Admission do
  @moduledoc """
  Records why an active TaskRun cannot be admitted and decides when to check again.

  The diagnosis lives on the run, so it exists before the first execution and
  survives restarts. It is written and logged only when it changes. Placement
  clears it in the transaction that admits the run.
  """

  require Logger

  alias Sacrum.Orchestrator.TaskRunPlacement
  alias Sacrum.Orchestrator.TaskRuns.Lookup
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{TaskRun, TaskRunAdmission}
  alias Sacrum.Repo.TaskDependencies
  alias Sacrum.TaskRuns.{AdmissionReason, Status}

  @doc """
  Runs an admission check and records its failure.

  Placement is observed first. A change during the check then differs from the
  recorded inputs and causes another check instead of being missed.
  """
  @spec attempt(TaskRun.t(), (-> result)) :: result when result: :ok | tuple()
  def attempt(%TaskRun{} = run, check) when is_function(check, 0) do
    observed = TaskRunPlacement.observe(run)

    with {:error, reason} = error <- check.() do
      record(run, reason, observed)
      error
    end
  end

  @doc "False while an owner conflict still has the inputs it was recorded with."
  @spec recheck?(TaskRun.t()) :: boolean()
  def recheck?(%TaskRun{admission_diagnosis: nil}), do: true

  def recheck?(%TaskRun{admission_diagnosis: diagnosis} = run) do
    AdmissionReason.automatic_retry?(diagnosis.code) or
      not match_inputs?(diagnosis, TaskRunPlacement.observe(run))
  end

  defp match_inputs?(diagnosis, observed),
    do: Map.take(diagnosis, TaskRunPlacement.observed_fields()) == observed

  @spec record(TaskRun.t(), term(), TaskRunPlacement.observation()) :: :ok
  def record(run, reason, observed \\ %{})

  def record(run, :blocked, _observed) do
    blockers = TaskDependencies.incomplete_direct_blockers([run.task_id])
    record(run, {:blocked, Map.get(blockers, run.task_id, [])})
  end

  def record(run, reason, observed) do
    diagnosis = diagnose(reason, observed)

    if same?(run.admission_diagnosis, diagnosis), do: :ok, else: persist(run, diagnosis)
  end

  defp diagnose({:blocked, ids}, _observed),
    do: %TaskRunAdmission{code: "blocked", blocker_task_ids: ids}

  defp diagnose({:missing_execution_profile = code, steps}, observed),
    do: struct(%TaskRunAdmission{code: code(code, observed), blocking_steps: steps}, observed)

  defp diagnose({code, unmet}, observed)
       when code in [:placement_policy_unmet, :dependency_inputs_unavailable],
       do: struct(%TaskRunAdmission{code: code(code, observed), unmet: unmet}, observed)

  defp diagnose(reason, observed),
    do: struct(%TaskRunAdmission{code: code(reason, observed)}, observed)

  # Placement queries report every excluded owner as not found.
  defp code(:daemon_not_found, observed) do
    pin = observed[:pinned_location_id]

    cond do
      is_nil(observed[:expected_daemon_status]) -> "daemon_not_found"
      observed.expected_daemon_status != "active" -> "daemon_not_enrolled"
      pin not in [nil, observed.expected_location_id] -> "pinned_location_conflict"
      true -> "checkout_not_ready"
    end
  end

  defp code(reason, _observed) when is_atom(reason), do: Atom.to_string(reason)
  defp code(reason, _observed) when is_tuple(reason), do: reason |> elem(0) |> to_string()

  defp same?(nil, _diagnosis), do: false
  defp same?(recorded, diagnosis), do: %{recorded | recorded_at: nil} == diagnosis

  # Callers can already hold a transaction, so a lost race must not roll it back.
  defp persist(run, diagnosis) do
    {:ok, result} =
      Repo.transact(fn ->
        with {:ok, locked} <- Lookup.lock_entry_cursor(run),
             true <- Status.stoppable?(locked.status),
             false <- same?(locked.admission_diagnosis, diagnosis),
             true <- still_blocked?(run.task_id, diagnosis) do
          locked
          |> TaskRun.admission_changeset(%{diagnosis | recorded_at: DateTime.utc_now()})
          |> Repo.update()
        else
          _ -> {:ok, :unchanged}
        end
      end)

    if match?(%TaskRun{}, result), do: log(result)
    :ok
  end

  # The last blocker can complete and admit the run before this transaction locks it.
  defp still_blocked?(task_id, %{code: "blocked", blocker_task_ids: ids}),
    do: ids != [] and TaskDependencies.incomplete_direct_blockers([task_id]) == %{task_id => ids}

  defp still_blocked?(_task_id, _diagnosis), do: true

  defp log(%TaskRun{admission_diagnosis: diagnosis} = run) do
    level = if diagnosis.code == "blocked", do: :info, else: :warning

    Logger.log(
      level,
      "[Admission] task=#{run.task_id} task_run=#{run.id} code=#{diagnosis.code} " <>
        "assigned_daemon=#{inspect(diagnosis.assigned_daemon_id)} " <>
        "expected_daemon=#{inspect(diagnosis.expected_daemon_id)} " <>
        "blockers=#{inspect(diagnosis.blocker_task_ids)} " <>
        "blocking_steps=#{inspect(Enum.map(diagnosis.blocking_steps, &{&1.step_id, &1.problem}))} " <>
        "unmet=#{inspect(diagnosis.unmet)} " <>
        "next_action=#{inspect(AdmissionReason.next_action(diagnosis.code))}"
    )
  end
end
