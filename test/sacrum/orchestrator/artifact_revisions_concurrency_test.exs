defmodule Sacrum.Orchestrator.ArtifactRevisionsConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Ecto.Multi
  alias Sacrum.Accounts.{Artifacts, Tasks}
  alias Sacrum.Orchestrator.{FSMData, OutputArtifact}
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Artifact, Task, User}

  setup do
    scope =
      committed(fn ->
        user = Fixtures.create_user()
        project = Fixtures.create_project(user)
        {:ok, task} = Tasks.insert(user.id, project.id, %{title: "Artifact race"})

        %{user: user, project: project, task: task}
      end)

    on_exit(fn -> committed(fn -> Repo.delete!(Repo.get!(User, scope.user.id)) end) end)
    scope
  end

  test "competing first writes and a duplicate delivery keep one revision per execution", ctx do
    [first, second] = for _ <- 1..2, do: Ecto.UUID.generate()
    held = from(t in Task, where: t.id == ^ctx.task.id, lock: "FOR UPDATE")

    results =
      race(held, [
        fn -> persist(ctx, first, "first") end,
        fn -> persist(ctx, first, "first") end,
        fn -> persist(ctx, second, "second") end
      ])

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert [%{id: artifact_id}] = Enum.uniq_by(Enum.map(results, &elem(&1, 1)), & &1.id)

    history = history(ctx, artifact_id)
    assert Enum.map(history, & &1.revision) == [2, 1]

    assert Enum.sort(Enum.map(history, &{&1.producing_execution_id, &1.body})) ==
             Enum.sort([{first, "first"}, {second, "second"}])

    # A replay of either execution leaves the winner in place.
    for {id, body} <- [{first, "first"}, {second, "second"}] do
      assert {:ok, _} = committed(fn -> persist(ctx, id, body) end)
    end

    assert history(ctx, artifact_id) == history
    assert latest(ctx).body == hd(history).body
  end

  # Model trace: with Locked = FALSE both writers read one revision and the
  # second commit loses the first. Output locks the task, an edit does not.
  test "an edit racing an output supersedes it instead of losing it", ctx do
    [original, next] = for _ <- 1..2, do: Ecto.UUID.generate()
    {:ok, artifact} = committed(fn -> persist(ctx, original, "original") end)
    held = from(a in Artifact, where: a.id == ^artifact.id, lock: "FOR UPDATE")

    assert [{:ok, _}, {:ok, _}] =
             race(held, [
               fn -> persist(ctx, next, "next") end,
               fn -> Artifacts.update(ctx.user.id, artifact.id, %{body: "edited"}) end
             ])

    [current, superseded, oldest] = history(ctx, artifact.id)

    assert {oldest.revision, oldest.body, oldest.producing_execution_id} ==
             {1, "original", original}

    assert Enum.sort([
             {current.body, current.producing_execution_id},
             {superseded.body, superseded.producing_execution_id}
           ]) == Enum.sort([{"edited", nil}, {"next", next}])

    assert {current.revision, superseded.revision} == {3, 2}
    assert latest(ctx).body == current.body
  end

  defp persist(ctx, execution_id, body) do
    data = %FSMData{user_id: ctx.user.id, project_id: ctx.project.id, task: ctx.task}
    prepared = {:ok, %{logical_name: "result", body: body, execution_id: execution_id}}

    with {:ok, %{output_artifact: artifact}} <-
           Multi.new()
           |> OutputArtifact.append_upsert_multi(data, prepared)
           |> Repo.transaction() do
      {:ok, artifact}
    end
  end

  defp history(ctx, artifact_id) do
    {:ok, history} = committed(fn -> Artifacts.list_revisions(ctx.user.id, artifact_id) end)
    history
  end

  defp latest(%{user: user, project: project, task: task}) do
    {:ok, artifact} =
      committed(fn ->
        Artifacts.get_for_subject_by_logical_name(user.id, project.id, "task", task.id, "result")
      end)

    artifact
  end

  # Releases the held row only once PostgreSQL reports every contender waiting.
  # The pool has only 4 connections on 2 cores, so at most 3 can contend.
  defp race(held, contenders) when length(contenders) <= 3 do
    parent = self()

    {:ok, tasks} =
      committed(fn ->
        Repo.transaction(fn ->
          Repo.one!(held)

          tasks =
            for contender <- contenders do
              Elixir.Task.async(fn ->
                committed(fn ->
                  %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
                  send(parent, {:backend, self(), backend})
                  contender.()
                end)
              end)
            end

          backends =
            for %{pid: pid} <- tasks do
              assert_receive {:backend, ^pid, backend}, 5_000
              backend
            end

          await_blocked(backends, System.monotonic_time(:millisecond) + 5_000)
          tasks
        end)
      end)

    Elixir.Task.await_many(tasks, 10_000)
  end

  defp await_blocked(backends, deadline) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE pid = ANY($1) AND wait_event_type = 'Lock'",
        [backends]
      )

    if count != length(backends) do
      assert System.monotonic_time(:millisecond) < deadline, "writes did not all contend"
      await_blocked(backends, deadline)
    end
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
