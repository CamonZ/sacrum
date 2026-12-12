defmodule Sacrum.Orchestrator.Routing.RouteCursorRaceTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures,
    only: [create_task_run: 3, create_user: 0, create_workflow: 3]

  import Sacrum.RouteFixtures

  alias Sacrum.Accounts.SessionLogs
  alias Sacrum.Accounts.SessionLogs.Ingestion
  alias Sacrum.HarnessFixture
  alias Sacrum.Orchestrator.ExecutionDispatcher
  alias Sacrum.Orchestrator.Routing.RouteStep
  alias Sacrum.Repo.Schemas.{SessionLog, StepExecution, Task, TaskRun}
  alias Sacrum.Routing.SessionDirective

  @interleavings [
    {:session_logs, :routed, :route_provenance_no_incoming_transition},
    {:output_changed, :route_provenance_stale_cursor, :routed},
    {:source_failed, :route_provenance_stale_cursor,
     :route_provenance_cursor_execution_not_found},
    {:source_in_other_run, :route_provenance_stale_cursor,
     :route_provenance_cursor_execution_not_found},
    {:source_in_other_workflow, :route_provenance_stale_cursor,
     :route_provenance_source_not_in_workflow},
    {:source_owned_by_other_user, :route_provenance_stale_cursor,
     :route_provenance_cursor_execution_not_found},
    {:cursor_replaced, :route_provenance_stale_cursor, :routed},
    {:run_owned_by_other_user, :route_provenance_stale_cursor, :task_run_not_found},
    {:run_stopping, {:task_run_not_dispatchable, :stopping},
     {:task_run_not_dispatchable, :stopping}}
  ]

  test "session logs persisted for the source after planning do not invalidate the route" do
    fixture =
      configured_intra_fixture(route_handoff_template(), &%{"mode" => "fork", "step_id" => &1.id})

    source = start_source_session(fixture)

    between_plan_and_commit(fn -> persist_session_logs(source) end)

    assert {{:next_state, :awaiting_execution}, routed, []} = route(fixture)
    assert_received {:interleaved, planned_execution_id, nil}

    persisted_source = Repo.get!(StepExecution, source.id)
    assert DateTime.after?(persisted_source.updated_at, source.updated_at)
    assert persisted_source.session_total_tokens == 46
    assert Repo.aggregate(where(SessionLog, step_execution_id: ^source.id), :count) == 2

    assert [audit] = route_audits(fixture)
    assert audit.id == planned_execution_id
    assert audit.handoff == fixture.handoff
    assert Repo.get!(TaskRun, fixture.task_run.id).latest_step_execution_id == audit.id

    task = Task |> Repo.get!(fixture.task.id) |> Repo.Tasks.preload_for_rendering()
    assert task.current_step_id == fixture.destination.id

    assert {:ok, routed.pending_session} ==
             SessionDirective.parse(%{"mode" => "fork", "step_id" => source.step_id})

    assert {:ok, _dispatched} =
             ExecutionDispatcher.create_and_dispatch(
               task,
               fixture.destination,
               fixture.task_run,
               routed.pending_handoff,
               session: routed.pending_session
             )

    assert [destination] = destination_executions(fixture)
    assert destination.handoff == fixture.handoff
    assert destination.resume_session_id == "native-source"
    assert destination.forked_from_execution_id == source.id
  end

  test "only authoritative changes after planning block the route and redelivery replans only valid inputs" do
    for {interleaving, first, redelivery} <- @interleavings do
      fixture = configured_intra_fixture()

      between_plan_and_commit(fn -> interleave(interleaving, fixture) end)
      assert {interleaving, outcome_kind(route(fixture))} == {interleaving, first}
      assert_received {:interleaved, planned_execution_id, nil}

      assert_route_effects(interleaving, first == :routed, fixture)

      if first == :routed do
        assert [%{id: ^planned_execution_id}] = route_audits(fixture)
      end

      assert {interleaving, outcome_kind(route(fixture))} == {interleaving, redelivery}
      assert_route_effects(interleaving, :routed in [first, redelivery], fixture)
    end
  end

  defp route(fixture),
    do: RouteStep.handle_deterministic_route_step(fixture.data, fixture.route, fixture.program)

  defp outcome_kind({{:next_state, :awaiting_execution}, _data, []}), do: :routed
  defp outcome_kind({{:error, reason}, _data, []}), do: reason

  defp assert_route_effects(interleaving, true, fixture) do
    assert {interleaving, [audit]} = {interleaving, route_audits(fixture)}

    run = Repo.get!(TaskRun, fixture.task_run.id)
    task = Repo.get!(Task, fixture.task.id)

    assert {interleaving, run.latest_step_execution_id, task.current_step_id} ==
             {interleaving, audit.id, fixture.destination.id}
  end

  defp assert_route_effects(interleaving, false, fixture) do
    task = Repo.get!(Task, fixture.task.id)

    assert {interleaving, route_audits(fixture), task.current_step_id,
            destination_executions(fixture)} ==
             {interleaving, [], fixture.route.id, []}
  end

  defp between_plan_and_commit(interleave) do
    handler = {__MODULE__, make_ref()}
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:sacrum, :routing, :route, :planned],
        fn _event, _measurements, %{route_execution_id: planned_execution_id}, _config ->
          if self() == owner do
            :telemetry.detach(handler)
            interleave.()
            committed = Repo.get(StepExecution, planned_execution_id)
            send(owner, {:interleaved, planned_execution_id, committed})
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp interleave(:session_logs, fixture), do: persist_session_logs(fixture.source_execution)

  defp interleave(:output_changed, fixture) do
    output = %{"route" => %{"result" => "approved", "handoff" => %{"review" => "changed"}}}
    change_source(fixture, output: Jason.encode!(output))
  end

  defp interleave(:source_failed, fixture), do: change_source(fixture, status: "failed")

  defp interleave(:source_in_other_run, fixture) do
    other_run = create_task_run(owner(fixture), fixture.task, %{status: :stopped})
    change_source(fixture, task_run_id: other_run.id)
  end

  defp interleave(:source_in_other_workflow, fixture) do
    project = %{id: fixture.data.project_id}
    other_workflow = create_workflow(owner(fixture), project, %{name: "Other workflow"})
    change_source(fixture, workflow_id: other_workflow.id)
  end

  defp interleave(:source_owned_by_other_user, fixture),
    do: change_source(fixture, user_id: create_user().id)

  defp interleave(:cursor_replaced, fixture) do
    source_step = fixture.data.steps[fixture.source_execution.step_id]

    replacement =
      create_source_execution(
        owner(fixture),
        fixture.task,
        fixture.workflow,
        source_step,
        fixture.task_run,
        fixture.source_handoff
      )

    update_cursor(fixture.task_run, replacement.id)
  end

  defp interleave(:run_owned_by_other_user, fixture),
    do: Repo.update!(Ecto.Changeset.change(fixture.task_run, user_id: create_user().id))

  defp interleave(:run_stopping, fixture),
    do: Repo.update!(TaskRun.update_changeset(fixture.task_run, %{status: :stopping}))

  defp change_source(fixture, changes),
    do: Repo.update!(Ecto.Changeset.change(fixture.source_execution, changes))

  defp owner(fixture), do: %{id: fixture.data.user_id}

  defp start_source_session(fixture) do
    fixture.source_execution
    |> Ecto.Changeset.change(
      harness: fixture.destination.harness,
      native_session_id: "native-source",
      conversation_root_execution_id: fixture.source_execution.id
    )
    |> Repo.update!()
  end

  defp persist_session_logs(source) do
    for event <- [HarnessFixture.text("late-text", "snapshot", "late"), usage_snapshot()] do
      {:ok, _log} =
        SessionLogs.insert(source.user_id, Map.put(event, :step_execution_id, source.id))
    end

    :flushed = Ingestion.flush(source.id)
  end

  defp usage_snapshot do
    tokens = %{
      "tokens" => %{"input_tokens" => 40, "cached_input_tokens" => 8, "output_tokens" => 6}
    }

    content =
      Jason.encode!(%{
        version: 1,
        event_id: "late-usage",
        stream_id: "usage",
        sequence: 1,
        timestamp: "2026-12-12T13:42:34Z",
        semantics: "snapshot",
        type: "usage",
        correlation: %{},
        data: %{"turn_delta" => tokens, "session_snapshot" => tokens}
      })

    %{logical_key: "harness:late-usage", content: content}
  end

  defp route_audits(fixture) do
    Repo.all(
      from e in StepExecution,
        where: e.task_id == ^fixture.task.id and e.step_id == ^fixture.route.id
    )
  end

  defp destination_executions(fixture) do
    Repo.all(
      from e in StepExecution,
        where: e.task_id == ^fixture.task.id and e.step_id == ^fixture.destination.id
    )
  end
end
