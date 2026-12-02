defmodule Sacrum.Orchestrator.TaskOrchestrator.TransitionsModelTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Orchestrator.TaskCompletion.Decision
  alias Sacrum.Orchestrator.TaskOrchestrator.Transitions
  alias Sacrum.Repo.Schemas.{StepExecution, Task, WorkflowStep}

  test "entry decisions cover every step type and session mode" do
    for type <- WorkflowStep.step_types(), mode <- [nil, :new, :fork, :resume] do
      session = if mode, do: %Sacrum.Routing.SessionDirective{mode: mode}
      step = %WorkflowStep{id: "0", step_type: type}

      data = %FSMData{
        user_id: "u",
        project_id: "p",
        task: %Task{current_step_id: "0"},
        steps: %{"0" => step},
        pending_session: session
      }

      if type != :llm_inference and mode in [:resume, :fork] do
        assert {:failed, failed, []} = Transitions.handle(:awaiting_execution, :run, data)
        assert failed.failure == {:dispatch_failed, {:session_requires_llm_inference, "0"}}
      else
        effect =
          case type do
            :finish -> :finish
            :stop -> :bypass_stop
            :route -> {:route, step}
            _ -> :restore
          end

        assert {:awaiting_execution, updated, [^effect]} =
                 Transitions.handle(:awaiting_execution, :run, data)

        assert updated.pending_session == if(type == :llm_inference, do: session)
      end
    end
  end

  test "a late pool grant is returned even during shutdown or after a restart" do
    data = %FSMData{user_id: "u", project_id: "p", task: %Task{}, slot_request: make_ref()}

    for state <- [
          :initializing,
          :awaiting_execution,
          :executing,
          :retry_backoff,
          :transitioning,
          :failed,
          :stopped,
          :completed
        ] do
      assert {^state, ^data, [{:release_slot, 9}]} =
               Transitions.handle(state, {:grant, make_ref(), {:ok, 9}}, data)
    end
  end

  test "leaving a terminal run releases its subscription, lease, and group once" do
    data = %FSMData{
      user_id: "u",
      project_id: "p",
      task: %Task{},
      slot_id: 7,
      subscription: "exec",
      slot_request: make_ref(),
      task_run_id: "root",
      concurrency_scope: %{id: "root", max_concurrency: 1}
    }

    for state <- [:failed, :completed, :stopped] do
      assert {^state, cleaned,
              [{:unsubscribe, "exec"}, {:release_slot, 7}, {:release_task_group, "root"}]} =
               Transitions.leave(state, data)

      assert cleaned.slot_request == nil
      assert {^state, ^cleaned, []} = Transitions.leave(state, cleaned)
    end
  end

  # The model tracks resource ownership independently of FSMData. Every grant
  # has a unique slot. Re-delivery of an already owned grant creates no lease.
  property "arbitrary event histories conserve grants and fence stale deliveries" do
    command =
      member_of([
        :late,
        :duplicate,
        :stale_status,
        :refused,
        :failed,
        :retry,
        :cancelled,
        :stopped,
        :invalidated,
        :pending,
        :resume,
        :busy,
        :bad_target,
        :restart,
        :stop
      ])

    check all(
            types <- list_of(member_of(WorkflowStep.step_types()), min_length: 1, max_length: 8),
            offsets <- list_of(integer(0..8), length: length(types)),
            commands <-
              list_of(frequency([{5, constant(:progress)}, {4, command}]),
                min_length: 4,
                max_length: 80
              )
          ) do
      steps =
        types
        |> Enum.with_index()
        |> Map.new(fn {type, i} ->
          id = to_string(i)
          {id, %WorkflowStep{id: id, step_type: type}}
        end)

      edges =
        offsets
        |> Enum.with_index()
        |> Map.new(fn {offset, i} ->
          {to_string(i), [to_string(rem(i + offset + 1, length(types)))]}
        end)

      data = %FSMData{
        task: %Task{id: "task", current_step_id: "0"},
        user_id: "u",
        project_id: "p",
        steps: steps,
        transitions: edges
      }

      model = %{
        phase: :awaiting_execution,
        cursor: "0",
        pending: nil,
        slot: nil,
        sub: nil,
        acquired: [],
        released: [],
        contention: 0
      }

      {model, data} = Enum.reduce(Enum.with_index(commands, 1), {model, data}, &drive/2)
      {_, _, cleanup} = Transitions.leave(:stopped, data)
      assert Enum.sort(model.acquired) == Enum.sort(model.released ++ releases(cleanup))
    end
  end

  defp drive({cmd, serial}, {m, data}) do
    {event, expected} = predict(cmd, serial, m, data)
    # Bypass and route outcomes carry the position already committed by the handler.
    data =
      case event do
        :bypassed -> %{data | task: %{data.task | current_step_id: expected.cursor}}
        {:route, _} -> %{data | task: %{data.task | current_step_id: expected.cursor}}
        _ -> data
      end

    {phase, actual, effects} = Transitions.handle(m.phase, event, data)
    check_outcome(event, m, actual, effects)
    assert phase == expected.phase
    assert actual.task.current_step_id == expected.cursor

    # These are shell operations. Only a request effect can create a pending
    # reference, and only an admitted daemon dispatch installs a subscription.
    {expected, actual} =
      cond do
        :request_slot in effects ->
          assert event == {:resume, :fresh}
          assert expected.pending == :requested
          ref = make_ref()
          {%{expected | pending: ref}, %{actual | slot_request: ref}}

        m.slot == nil and expected.slot != nil ->
          id = "exec-#{serial}"
          exec = %StepExecution{id: id, step_id: m.cursor, status: "started"}

          {%{expected | sub: id},
           %{actual | subscription: id, current_execution_id: id, current_execution: exec}}

        true ->
          {expected, actual}
      end

    assert actual.slot_id == expected.slot
    assert actual.slot_request == expected.pending
    assert actual.subscription == expected.sub
    if cmd == :stale_status, do: assert(effects == [])
    if m.sub && !expected.sub, do: assert({:unsubscribe, m.sub} in effects)
    released = m.released ++ releases(effects)
    assert Enum.sort(expected.acquired) == Enum.sort(released ++ List.wrap(expected.slot))
    expected = %{expected | released: released}

    if cmd == :restart and phase in [:failed, :completed, :stopped] and
         is_map(data.steps[expected.cursor]) do
      {%{expected | phase: :awaiting_execution, contention: 0},
       %{actual | failure: nil, current_execution_id: nil, current_execution: nil}}
    else
      {expected, actual}
    end
  end

  defp check_outcome({:grant, ref, {:error, reason}}, %{pending: ref}, actual, _),
    do: assert(actual.failure == reason)

  defp check_outcome({:execution, id, status}, %{phase: :executing, sub: id}, actual, effects)
       when is_binary(id) do
    case status do
      "failed" -> assert {:evaluate_retry, id} in effects
      "completed" -> assert actual.current_execution.status == status
      _ -> assert actual.failure == status
    end
  end

  defp check_outcome({:retry, delay}, _, _, effects),
    do: assert({:state_timeout, delay, :retry} in effects)

  defp check_outcome({:wait_children, :retry_entry, n}, _, _, effects) do
    delays = [20, 40, 80]

    if n < length(delays),
      do: assert(effects == [{:state_timeout, Enum.at(delays, n), {:wait_children, n + 1}}]),
      else: assert(effects == [])
  end

  defp check_outcome({:advanced, _, _, decision}, _, actual, effects) do
    assert actual.current_execution_id == nil
    assert actual.current_execution == nil

    case decision do
      {:failed, reason} ->
        assert actual.failure == reason

      {:stop, :normal, %{outcome_kind: "completed"}} ->
        assert {:notify_task_completed, actual.task.id} in effects

      _ ->
        :ok
    end
  end

  defp check_outcome(_, _, _, _), do: :ok

  defp releases(effects), do: for({:release_slot, id} <- effects, do: id)

  defp predict(:late, n, m, _),
    do: {{:grant, make_ref(), {:ok, n}}, %{m | acquired: [n | m.acquired]}}

  defp predict(:duplicate, _, %{slot: slot} = m, _) when not is_nil(slot),
    do: {{:grant, make_ref(), {:ok, slot}}, m}

  defp predict(:stale_status, _, m, _), do: {{:execution, "unknown", "completed"}, m}

  defp predict(cmd, n, %{phase: :awaiting_execution, pending: ref} = m, _)
       when is_reference(ref) and cmd in [:progress, :refused] do
    if cmd == :refused do
      {{:grant, ref, {:error, :pool_overloaded}}, leave(m, :failed)}
    else
      {{:grant, ref, {:ok, n}},
       %{m | phase: :executing, pending: nil, slot: n, acquired: [n | m.acquired]}}
    end
  end

  defp predict(cmd, n, %{phase: :awaiting_execution, pending: nil} = m, data)
       when cmd in [:pending, :resume, :progress] do
    type = data.steps[m.cursor].step_type

    case {cmd, type} do
      {:pending, :wait_children} ->
        {{:resume, :children_pending}, leave(m, :stopped)}

      {:pending, :human_input} ->
        {{:resume, :human_input_waiting}, leave(m, :stopped)}

      {:resume, :wait_children} ->
        exec = %StepExecution{id: "wait-#{n}", step_id: m.cursor}
        {{:resume, {:wait_children, exec}}, %{m | phase: :transitioning}}

      {:resume, _} ->
        {{:resume, :completed_cursor}, %{m | phase: :transitioning}}

      {_, t} when t in [:wait_children, :human_input] ->
        {{:resume, :fresh}, %{m | phase: :executing}}

      {_, :finish} ->
        {:finished, %{m | phase: :completed}}

      {_, :stop} ->
        [target] = data.transitions[m.cursor]
        {:bypassed, %{m | cursor: target}}

      {_, :route} ->
        [target] = data.transitions[m.cursor]
        decision = Decision.next_state_decision(target, data)

        state =
          if data.steps[target].step_type in [:stop, :finish],
            do: :stopped,
            else: :awaiting_execution

        {{:route, decision}, %{m | phase: state, cursor: target}}

      _ ->
        {{:resume, :fresh}, %{m | pending: :requested}}
    end
  end

  defp predict(cmd, _, %{phase: :executing, sub: id} = m, _)
       when is_binary(id) and
              cmd in [:progress, :cancelled, :stopped, :invalidated, :failed, :retry] do
    case cmd do
      :retry -> {{:retry, 30}, leave(m, :retry_backoff)}
      :failed -> {{:execution, id, "failed"}, m}
      :progress -> {{:execution, id, "completed"}, leave(m, :transitioning)}
      status -> {{:execution, id, Atom.to_string(status)}, leave(m, :failed)}
    end
  end

  defp predict(:stop, _, %{phase: :executing} = m, _), do: {:stale_dispatch, leave(m, :stopped)}

  defp predict(:progress, _, %{phase: :retry_backoff} = m, _),
    do: {:retry, %{m | phase: :awaiting_execution}}

  defp predict(cmd, _, %{phase: :executing, sub: nil} = m, data) when cmd in [:progress, :busy] do
    case {data.steps[m.cursor].step_type, cmd, m.contention} do
      {:human_input, _, _} -> {{:human_input, :parked}, leave(m, :stopped)}
      {:wait_children, :busy, 3} -> {{:wait_children, :retry_entry, 3}, leave(m, :stopped)}
      {:wait_children, :busy, n} -> {{:wait_children, :retry_entry, n}, %{m | contention: n + 1}}
      {:wait_children, _, n} -> {{:wait_children, :advance_parent, n}, leave(m, :transitioning)}
    end
  end

  defp predict(cmd, _, %{phase: :transitioning} = m, data) when cmd in [:progress, :bad_target] do
    [target] = data.transitions[m.cursor]
    target = if cmd == :bad_target, do: "missing", else: target
    decision = Decision.next_state_decision(target, data)

    next =
      case data.steps[target] do
        nil -> :failed
        %{step_type: t} when t in [:stop, :finish] -> :stopped
        _ -> :awaiting_execution
      end

    changes = %{task: %{data.task | current_step_id: target}}
    {{:advanced, changes, nil, decision}, %{leave(m, next) | cursor: target, contention: 0}}
  end

  defp predict(_, _, m, _), do: {{:execution, "unknown", "completed"}, m}

  defp leave(m, phase), do: %{m | phase: phase, slot: nil, sub: nil, pending: nil}
end
