defmodule Sacrum.Orchestrator.ArtifactRevisionsPropertyTest do
  @moduledoc """
  Compares generated artifact histories with a pure model.

  Two tasks share one logical name and own three completed executions each.
  Outputs are replayed, rolled back, left unpersisted and interleaved with
  edits by the owner and another account. Bodies come from a small set, so
  different writers often store the same bytes.
  """

  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Ecto.Multi
  alias Sacrum.Accounts.Artifacts
  alias Sacrum.Orchestrator.{FSMData, OutputArtifact}
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.LlmInference

  @bodies [~s({"result":"x"}), ~s({"result":"y"})]

  setup do
    user = Fixtures.create_user()
    %{user: user, other: Fixtures.create_user(), project: Fixtures.create_project(user)}
  end

  property "revisions, producers and latest lookup match the write model", ctx do
    check all(
            workflow_name <- name(),
            logical_name <- name(),
            outputs <- list_of(member_of(@bodies), length: 6),
            commands <- list_of(command(), min_length: 1, max_length: 12),
            max_runs: 80
          ) do
      scopes = create_scopes(ctx, workflow_name, logical_name, outputs)

      Enum.reduce(commands, {%{0 => [], 1 => []}, %{0 => [], 1 => []}}, fn command,
                                                                           {model, stored} ->
        run(command, ctx, scopes, stored)
        model = predict(command, scopes, model)

        {model, assert_history(ctx, scopes, model, stored)}
      end)
    end
  end

  defp name do
    :printable
    |> string(min_length: 1, max_length: 40)
    |> filter(&(String.trim(&1) != ""))
  end

  defp command do
    scope = member_of([0, 1])
    execution = member_of([0, 1, 2])

    frequency([
      {6, tuple({constant(:output), scope, execution})},
      {1, tuple({constant(:unpersisted), scope, execution})},
      {1, tuple({constant(:rollback), scope, execution})},
      {3, tuple({constant(:edit), scope, member_of(@bodies)})},
      {1, tuple({constant(:foreign_edit), scope, member_of(@bodies)})}
    ])
  end

  defp create_scopes(%{user: user, project: project}, workflow_name, logical_name, outputs) do
    workflow = Fixtures.create_workflow(user, project, %{name: workflow_name})
    source = Fixtures.create_step(user, workflow, %{})

    step = %{
      source
      | config: %LlmInference{output_schema: %{"type" => "object"}},
        persistence_options: %{"artifact" => %{"logical_name" => logical_name}}
    }

    for {outputs, index} <- outputs |> Enum.chunk_every(3) |> Enum.with_index(), into: %{} do
      task = Fixtures.create_task(user, project, workflow)
      run = Fixtures.create_task_run(user, task)

      executions =
        for output <- outputs do
          Fixtures.create_step_execution(user, task, workflow, source, %{
            "task_run_id" => run.id,
            "status" => "completed",
            "output" => output
          })
        end

      data = %FSMData{user_id: user.id, project_id: project.id, task: task, task_run_id: run.id}
      {index, %{data: data, step: step, name: logical_name, executions: executions}}
    end
  end

  defp run({:output, index, execution}, _ctx, scopes, _stored) do
    assert {:ok, _} = Repo.transaction(persist(scopes[index], execution))
  end

  defp run({:unpersisted, index, execution}, _ctx, scopes, _stored) do
    scope = put_in(scopes[index], [:step, Access.key!(:persistence_options)], %{})
    assert {:ok, changes} = Repo.transaction(persist(scope, execution))
    assert changes == %{}
  end

  defp run({:rollback, index, execution}, _ctx, scopes, _stored) do
    assert {:error, :later, :abort, _} =
             scopes[index]
             |> persist(execution)
             |> Multi.error(:later, :abort)
             |> Repo.transaction()
  end

  defp run({edit, index, body}, ctx, _scopes, stored) when edit in [:edit, :foreign_edit] do
    case {edit, stored[index]} do
      {_, []} ->
        :ok

      {:edit, [current | _]} ->
        assert {:ok, %{body: ^body}} =
                 Artifacts.update(ctx.user.id, current.artifact_id, %{body: body})

      {:foreign_edit, [current | _]} ->
        assert {:error, :not_found} =
                 Artifacts.update(ctx.other.id, current.artifact_id, %{body: body})
    end
  end

  defp persist(scope, execution) do
    data = %{scope.data | current_execution_id: Enum.at(scope.executions, execution).id}
    prepared = OutputArtifact.prepare_completed(data, scope.step)
    OutputArtifact.append_upsert_multi(Multi.new(), data, prepared)
  end

  defp predict({:output, index, execution}, scopes, model) do
    %{id: id, output: body} = Enum.at(scopes[index].executions, execution)
    replayed? = Enum.any?(model[index], fn {_, producer} -> producer == id end)

    if replayed?, do: model, else: Map.update!(model, index, &[{body, id} | &1])
  end

  defp predict({:edit, index, body}, _scopes, model) do
    case model[index] do
      [] -> model
      [{^body, _} | _] -> model
      history -> Map.put(model, index, [{body, nil} | history])
    end
  end

  defp predict(_ineffective, _scopes, model), do: model

  defp assert_history(ctx, scopes, model, stored) do
    for {index, scope} <- scopes, into: %{} do
      history = history(ctx, scope)

      assert Enum.map(history, &{&1.body, &1.producing_execution_id}) == model[index]
      assert Enum.map(history, & &1.revision) == Enum.to_list(length(history)..1//-1)
      assert Enum.take(history, -length(stored[index])) == stored[index]

      {index, history}
    end
  end

  defp history(%{user: user, other: other, project: project}, scope) do
    lookup = &Artifacts.get_for_subject_by_logical_name(&1, project.id, "task", &2, scope.name)
    assert {:error, :not_found} = lookup.(other.id, scope.data.task.id)

    case lookup.(user.id, scope.data.task.id) do
      {:error, :not_found} ->
        []

      {:ok, latest} ->
        assert {:error, :not_found} = Artifacts.list_revisions(other.id, latest.id)
        assert {:ok, [current | _] = history} = Artifacts.list_revisions(user.id, latest.id)
        assert {current.revision, current.body} == {latest.revision, latest.body}
        history
    end
  end
end
