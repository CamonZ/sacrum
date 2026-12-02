defmodule Sacrum.Orchestrator.TaskOrchestrator.TransitionsModelTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.{FSMData, TaskCompletion}
  alias Sacrum.Orchestrator.TaskOrchestrator.Transitions
  alias Sacrum.Repo.Schemas.{StepExecution, Task, WorkflowStep}

  alias Sacrum.Routing.SessionDirective

  test "entry routes every step type and preserves session continuation only for LLM steps" do
    {initial, _} = graph([{:execute, 0}], :finish)

    for type <- WorkflowStep.step_types(), mode <- [nil, :new, :fork, :resume] do
      session = if mode, do: %SessionDirective{mode: mode}
      data = %{initial | pending_session: session}
      step = %WorkflowStep{id: "0", step_type: type}

      expected =
        cond do
          type == :llm_inference ->
            {:resume, data}

          mode in [:resume, :fork] ->
            {:fail, {:dispatch_failed, {:session_requires_llm_inference, "0"}}}

          type in [:finish, :stop, :route] ->
            {type, initial}

          true ->
            {:resume, initial}
        end

      assert Transitions.entry(data, step) == expected
    end
  end

  property "termination releases only the resources owned at interruption, exactly once" do
    check all(
            slot <- one_of([constant(nil), positive_integer()]),
            subscription <- one_of([constant(nil), string(:alphanumeric, min_length: 1)])
          ) do
      {initial, _} = graph([{:execute, 0}], :finish)
      interrupted = %{initial | slot_id: slot, subscription: subscription}
      {:stopped, cleaned, effects} = Transitions.leave(:stopped, interrupted)

      assert effects ==
               List.wrap(if(subscription, do: {:unsubscribe, subscription})) ++
                 List.wrap(if(slot, do: {:release_slot, slot}))

      assert {:stopped, ^cleaned, []} = Transitions.leave(:stopped, cleaned)
    end
  end

  # Each command represents a visit observed by the shell. The graph supplies
  # the expected destination independently of the cursor carried by the FSM.
  # Each simulated pool grant has a unique slot and exactly one expected release.
  property "visits follow graph edges, fence stale deliveries, and balance each grant" do
    node = tuple({member_of([:execute, :wait_children]), integer(0..10)})

    command =
      tuple({
        member_of([:complete, :resume, :pending, :cancel, :invalidate, :stop, :retry, :exhaust]),
        integer(0..3),
        integer(0..800)
      })

    check all(
            nodes <- list_of(node, min_length: 1, max_length: 8),
            boundary <- member_of([:finish, :stop]),
            commands <- list_of(command, min_length: 1, max_length: 35)
          ) do
      {data, edges} = graph(nodes, boundary)

      Enum.reduce(Enum.with_index(commands, 1), {data, "0"}, fn {command, serial},
                                                                {data, cursor} ->
        assert data.task.current_step_id == cursor
        assert data.slot_id == nil
        assert data.subscription == nil
        step = Map.fetch!(data.steps, cursor)
        assert {:resume, ^data} = Transitions.entry(data, step)
        target = Map.fetch!(edges, cursor)
        {state, data} = visit(step.step_type, command, serial, data)

        case state do
          :transitioning ->
            advance(data, target)

          :awaiting_execution ->
            # A backoff timeout always retries this same visit.
            {data, cursor}

          terminal when terminal in [:stopped, :failed] ->
            assert_inert(terminal, data)
            # A new owner reconstructs the visit from the durable position.
            {restart(data, cursor), cursor}
        end
      end)
    end
  end

  defp graph(nodes, boundary) do
    size = length(nodes)

    steps =
      (Enum.map(nodes, &elem(&1, 0)) ++ [boundary])
      |> Enum.with_index()
      |> Map.new(fn {type, index} ->
        id = to_string(index)
        {id, %WorkflowStep{id: id, step_type: type}}
      end)

    edges =
      nodes
      |> Enum.with_index()
      |> Map.new(fn {{_, offset}, index} ->
        {to_string(index), to_string(rem(index + 1 + offset, size + 1))}
      end)

    task = %Task{id: "task", current_step_id: "0"}

    {%FSMData{
       task: task,
       user_id: "user",
       project_id: "project",
       steps: steps,
       transitions: Map.new(edges, fn {from, to} -> {from, [to]} end)
     }, edges}
  end

  defp visit(:wait_children, {:pending, _, _}, _, data) do
    assert {:stopped, ^data, []} =
             Transitions.handle(:awaiting_execution, {:resume, :children_pending}, data)

    {:stopped, data}
  end

  defp visit(:wait_children, {:resume, _, _}, serial, data) do
    execution = %StepExecution{id: "waiting-#{serial}", step_id: data.task.current_step_id}

    assert {:transitioning, updated, []} =
             Transitions.handle(:awaiting_execution, {:resume, {:wait_children, execution}}, data)

    assert updated.current_execution == execution
    assert updated.current_execution_id == execution.id
    {:transitioning, updated}
  end

  defp visit(:wait_children, {command, busy_count, _}, _, data) do
    assert {:executing, ^data, []} =
             Transitions.handle(:awaiting_execution, {:resume, :fresh}, data)

    assert {:executing, ^data, []} =
             Transitions.handle(:executing, {:execution, nil, "completed"}, data)

    # Follow the timer emitted by the core. Contention may last past all three retries.
    for {delay, attempt} <- Enum.take(Enum.with_index([20, 40, 80]), busy_count) do
      expected_timeout = {:state_timeout, delay, {:wait_children, attempt + 1}}

      assert {:executing, ^data, [^expected_timeout]} =
               Transitions.handle(:executing, {:wait_children, :retry_entry, attempt}, data)
    end

    {outcome, expected} =
      case command do
        :retry when busy_count == 3 -> {:retry_entry, :stopped}
        :exhaust -> {:error_parent, :failed}
        :stop -> {:stop_parent, :stopped}
        :invalidate -> {:stale_cursor, :stopped}
        _ -> {:advance_parent, :transitioning}
      end

    assert {^expected, ^data, []} =
             Transitions.handle(:executing, {:wait_children, outcome, busy_count}, data)

    {expected, data}
  end

  defp visit(:execute, {:resume, _, _}, serial, data) do
    execution = %StepExecution{id: "completed-#{serial}", status: "completed"}
    data = %{data | current_execution: execution, current_execution_id: execution.id}

    assert {:transitioning, ^data, []} =
             Transitions.handle(:awaiting_execution, {:resume, :completed_cursor}, data)

    {:transitioning, data}
  end

  defp visit(:execute, {command, _, delay}, serial, data) do
    assert {:awaiting_execution, ^data, [:request_slot]} =
             Transitions.handle(:awaiting_execution, {:resume, :fresh}, data)

    ref = make_ref()
    data = %{data | slot_request: ref}

    assert {:awaiting_execution, ^data, []} =
             Transitions.handle(:awaiting_execution, {:grant, make_ref(), {:ok, serial}}, data)

    assert {:executing, granted, []} =
             Transitions.handle(:awaiting_execution, {:grant, ref, {:ok, serial}}, data)

    assert granted.slot_request == nil
    assert granted.slot_id == serial

    id = "attempt-#{serial}"
    execution = %StepExecution{id: id, step_id: data.task.current_step_id, status: "queued"}
    data = %{granted | current_execution_id: id, current_execution: execution, subscription: id}

    assert {:executing, ^data, []} =
             Transitions.handle(:executing, {:execution, "previous-#{serial}", "completed"}, data)

    cleanup = [{:unsubscribe, id}, {:release_slot, serial}]
    run_attempt(command, delay, id, data, cleanup)
  end

  defp run_attempt(:retry, delay, id, data, cleanup) do
    failed = report_failure(id, data)

    assert {:retry_backoff, waiting, effects} =
             Transitions.handle(:executing, {:retry, delay}, failed)

    assert effects == cleanup ++ [{:state_timeout, delay, :retry}]
    assert waiting.slot_id == nil
    assert waiting.subscription == nil

    assert {:retry_backoff, ^waiting, []} =
             Transitions.handle(:retry_backoff, {:execution, id, "completed"}, waiting)

    assert {:awaiting_execution, ^waiting, []} =
             Transitions.handle(:retry_backoff, :retry, waiting)

    {:awaiting_execution, waiting}
  end

  defp run_attempt(:exhaust, _, id, data, cleanup) do
    failed = report_failure(id, data)

    assert {:failed, terminal, ^cleanup} =
             Transitions.handle(:executing, {:retry_stopped, :exhausted}, failed)

    assert terminal.failure == :exhausted
    {:failed, terminal}
  end

  defp run_attempt(command, _, id, data, cleanup) do
    {event, expected} =
      case command do
        :cancel -> {{:execution, id, "cancelled"}, :failed}
        :invalidate -> {{:execution, id, "invalidated"}, :failed}
        :stop -> {:stale_dispatch, :stopped}
        _ -> {{:execution, id, "completed"}, :transitioning}
      end

    assert {^expected, next, ^cleanup} = Transitions.handle(:executing, event, data)
    assert next.slot_id == nil
    assert next.subscription == nil
    {expected, next}
  end

  defp report_failure(id, data) do
    assert {:executing, failed, [{:evaluate_retry, ^id}]} =
             Transitions.handle(:executing, {:execution, id, "failed"}, data)

    assert failed.current_execution.status == "failed"
    failed
  end

  defp advance(data, target) do
    changes = %{task: %{data.task | current_step_id: target}}
    decision = TaskCompletion.next_state_decision(target, data)

    {state, advanced, effects} =
      Transitions.handle(:transitioning, {:advanced, changes, nil, decision}, data)

    # Durable retry history is per visit. Never inherit an attempt on advance,
    # including a self-edge, where comparing the two step IDs is insufficient.
    assert advanced.task.current_step_id == target
    assert advanced.current_execution == nil
    assert advanced.current_execution_id == nil

    case data.steps[target].step_type do
      terminal when terminal in [:stop, :finish] ->
        assert state == :stopped
        expected = if terminal == :finish, do: [{:notify_task_completed, data.task.id}], else: []
        assert effects == expected
        assert_inert(state, advanced)
        {restart(advanced, "0"), "0"}

      _ ->
        assert state == :awaiting_execution
        assert effects == []
        {advanced, target}
    end
  end

  defp assert_inert(state, data) do
    for event <- [
          :retry,
          {:resume, :fresh},
          {:grant, make_ref(), {:ok, 1}},
          {:execution, data.current_execution_id, "completed"}
        ] do
      assert {^state, ^data, []} = Transitions.handle(state, event, data)
    end
  end

  defp restart(data, cursor) do
    %FSMData{
      user_id: data.user_id,
      project_id: data.project_id,
      steps: data.steps,
      transitions: data.transitions,
      task: %{data.task | current_step_id: cursor}
    }
  end
end
