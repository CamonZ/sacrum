defmodule Sacrum.Orchestrator.Routing.HumanInput.DraftModelTest do
  use Sacrum.DataCase, async: false
  use ExUnitProperties

  alias Sacrum.Orchestrator.{FSMData, TaskRegistry}
  alias Sacrum.Orchestrator.Routing.HumanInput
  alias Sacrum.Orchestrator.Routing.HumanInput.Draft
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Repo.Schemas.{Artifact, ArtifactLink, StepExecution, TaskRun}

  @fields [
    {%{"type" => "string"}, "yes"},
    {%{"type" => "boolean"}, false},
    {%{"type" => "integer"}, 0},
    {%{"type" => "number"}, 1.5},
    {%{"type" => "string", "enum" => ["a", "b"]}, "b"},
    {%{"type" => "array", "items" => %{"type" => "string", "enum" => ["b"]}}, ["b"]}
  ]

  setup do
    user = Fixtures.create_user()
    %{user: user}
  end

  property "draft commands agree with the persisted waiting/consumed model", context do
    commands =
      member_of([
        :set,
        :remove,
        :invalid,
        :unknown,
        :mixed_unknown,
        :mixed,
        :fill,
        :submit,
        :seed_next_attempt
      ])

    check all(
            definitions <- list_of(member_of(@fields), min_length: 2, max_length: 5),
            required_flags <- list_of(boolean(), length: length(definitions)),
            trace <-
              list_of(tuple({commands, non_negative_integer()}), min_length: 1, max_length: 30),
            max_runs: 60
          ) do
      fields = Enum.with_index(definitions, fn field, i -> {"f#{i}", field} end)
      keys = Enum.map(fields, &elem(&1, 0))

      schema = %{
        "type" => "object",
        "properties" => Map.new(fields, fn {key, {type, _}} -> {key, type} end),
        "required" => for({key, true} <- Enum.zip(keys, required_flags), do: key)
      }

      values = Map.new(fields, fn {key, {_, value}} -> {key, value} end)
      project = Fixtures.create_project(context.user)
      workflow = Fixtures.create_workflow(context.user, project)

      step =
        Fixtures.create_step(context.user, workflow, %{
          step_type: "human_input",
          config: %{output_schema: schema, artifact: "response"}
        })

      task = Fixtures.create_task(context.user, project, workflow)
      {:ok, _} = Registry.register(TaskRegistry, task.id, nil)
      run = Fixtures.create_task_run(context.user, task)

      gate = %{
        user: context.user,
        task: task,
        step: step,
        run: run,
        required: schema["required"],
        samples: values
      }

      Enum.reduce(trace, attempt(gate, %{}, %{}), fn {command, index}, state ->
        key = Enum.at(keys, rem(index, length(keys)))
        next = command(command, key, gate, state)
        assert_state(gate, next)
        next
      end)
    end
  end

  defp attempt(gate, values, artifacts) do
    data = %FSMData{
      user_id: gate.user.id,
      task: gate.task,
      project_id: gate.task.project_id,
      task_run_id: gate.run.id,
      slot_id: 1
    }

    assert {:parked, %{current_execution_id: id, slot_id: nil}, [{:release_slot, 1}]} =
             HumanInput.handle_entry(data, gate.task, gate.step)

    %{
      execution: Repo.get!(StepExecution, id),
      values: values,
      status: :waiting,
      artifacts: artifacts
    }
  end

  defp command(:seed_next_attempt, key, gate, %{status: :queued} = state) do
    # Historical responses can contain fields that are now unknown or invalid.
    historical = state.values |> Map.put(key, %{}) |> Map.put("retired", true)
    seed = Draft.seed(gate.step.config, Jason.encode!(historical))
    assert seed == Map.delete(state.values, key)
    assert Draft.view(%{state.execution | draft: seed}).invalid == []
    attempt(gate, state.values, state.artifacts)
  end

  defp command(:seed_next_attempt, _key, _gate, state), do: state

  defp command(:submit, _key, gate, state) do
    before = Repo.reload!(state.execution)
    result = Draft.submit(gate.user.id, before.id)
    missing = gate.required -- Map.keys(state.values)

    case {state.status, missing} do
      {:waiting, []} ->
        assert {:ok, %{complete: true}} = result
        %{state | status: :queued, artifacts: Map.put(state.artifacts, before.id, state.values)}

      {:waiting, missing} ->
        assert {:error, {:draft_incomplete, ^missing}} = result
        assert Repo.reload!(before) == before
        state

      {:queued, _} ->
        assert {:error, :human_input_execution_not_waiting} = result
        assert Repo.reload!(before) == before
        state
    end
  end

  defp command(kind, key, gate, state) do
    valid = Map.fetch!(gate.samples, key)

    patch =
      case kind do
        :set -> %{key => valid}
        :remove -> %{key => nil}
        :invalid -> %{key => %{}}
        :unknown -> %{"unknown" => valid}
        :mixed_unknown -> Map.put(gate.samples, "unknown", valid)
        :mixed -> Map.put(gate.samples, key, %{})
        :fill -> gate.samples
      end

    before = Repo.reload!(state.execution)
    result = Draft.set(gate.user.id, before.id, patch)

    if state.status == :waiting and kind in [:set, :remove, :fill] do
      assert {:ok, %{updated_at: %DateTime{}}} = result

      %{
        state
        | values: Map.merge(state.values, patch) |> Map.reject(fn {_, value} -> is_nil(value) end)
      }
    else
      cond do
        state.status == :queued ->
          assert {:error, :human_input_execution_not_waiting} = result

        kind in [:unknown, :mixed_unknown] ->
          assert {:error, {:unknown_draft_field, ["unknown"]}} = result

        true ->
          assert {:error, {:invalid_human_input, {:validation_failed, messages}}} = result
          assert messages != []
          assert Enum.all?(messages, &String.starts_with?(&1, "/#{key}:"))
      end

      assert Repo.reload!(before) == before
      state
    end
  end

  defp assert_state(gate, state) do
    missing = gate.required -- Map.keys(state.values)
    assert {:ok, view} = Draft.get(gate.user.id, state.execution.id)
    assert view.values == state.values
    assert view.invalid == []
    assert view.missing == missing
    assert view.complete == (missing == [])

    stored = Repo.reload!(state.execution)
    assert stored.draft == state.values
    run = Repo.get!(TaskRun, gate.run.id)
    assert run.status == state.status
    assert run.latest_step_execution_id == stored.id

    project_id = gate.task.project_id
    artifacts = Repo.all(from a in Artifact, where: a.project_id == ^project_id)
    links = Repo.all(from l in ArtifactLink, where: l.project_id == ^project_id)
    assert length(artifacts) == map_size(state.artifacts)
    assert length(links) == map_size(state.artifacts)
    by_id = Map.new(artifacts, &{&1.id, &1})
    assert MapSet.new(links, & &1.artifact_id) == MapSet.new(Map.keys(by_id))

    persisted =
      Map.new(links, fn link ->
        assert link.subject_type == "step_execution"
        assert link.logical_name == "response"
        artifact = Map.fetch!(by_id, link.artifact_id)
        assert artifact.filename == "response.json"
        {link.subject_id, Jason.decode!(artifact.body)}
      end)

    assert persisted == state.artifacts

    if state.status == :queued do
      assert stored.status == "completed"
      assert Jason.decode!(stored.output) == state.values
    else
      assert stored.status == "waiting"
      assert is_nil(stored.output)
    end
  end
end
