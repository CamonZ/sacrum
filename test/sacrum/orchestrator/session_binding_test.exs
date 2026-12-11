defmodule Sacrum.Orchestrator.SessionBindingTest do
  use Sacrum.DataCase, async: true

  use ExUnitProperties

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{EntrySession, ExecutionDispatcher, FSMData, SessionBinding}
  alias Sacrum.QueryCounter
  alias Sacrum.Repo.Schemas.{StepExecution, Task, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.LlmInference

  alias Sacrum.Routing.SessionDirective

  @config %{"agent_config" => %{"model" => "test-model"}, "prompt" => "do the work"}

  test "llm_inference step config rejects session" do
    refute Map.has_key?(%LlmInference{}, :session)

    changeset =
      WorkflowStep.create_changeset(%WorkflowStep{}, %{
        "name" => "Implement",
        "step_type" => "llm_inference",
        "harness" => "codex",
        "config" => Map.put(@config, "session", %{"name" => "impl", "mode" => "new"})
      })

    assert "$.session: is not supported for llm_inference steps" in errors_on(changeset).config
  end

  describe "dispatch" do
    setup :setup_context

    test "malformed dispatch directives fail before any query", ctx do
      step = create_step(ctx, "Destination")

      for {directive, path} <- [
            {%{"mode" => "resume"}, "$.session.step_id"},
            {%SessionDirective{mode: :resume}, "$.session.step_id"},
            {%SessionDirective{mode: :fork, step_id: step.id, task_run_id: ""},
             "$.session.task_run_id"},
            {%{"mode" => "fork", "step_id" => step.id, "task_run_id" => ""},
             "$.session.task_run_id"}
          ] do
        assert {{:error, {:invalid_session_directive, %{path: ^path}}}, []} =
                 QueryCounter.capture(fn ->
                   SessionBinding.resolve(ctx.task_run, step, directive, Ecto.UUID.generate())
                 end)
      end
    end

    test "a malformed directive fails dispatch and records its reason", ctx do
      step = create_step(ctx, "Destination")

      assert {:error, {:invalid_session_directive, %{path: "$.session.step_id"}}} =
               dispatch(ctx, step, %{"mode" => "resume"})

      run = Repo.reload!(ctx.task_run)
      assert run.status == :failed
      assert run.outcome_kind == "dispatch_failed"
      assert run.outcome_context["reason"] =~ "$.session.step_id"
    end

    test "stop bypass only looks for a preceding run with a continuation and current run", ctx do
      edge = {ctx.task.current_step_id, Ecto.UUID.generate()}
      {source, destination} = edge

      data = %FSMData{
        task: ctx.task,
        user_id: ctx.user.id,
        project_id: ctx.project.id,
        task_run_id: ctx.task_run.id
      }

      for {run_id, expected} <- [
            {data.task_run_id, nil},
            {data.task_run_id, %SessionDirective{mode: :new}},
            {nil, %SessionDirective{mode: :resume, step_id: destination}}
          ] do
        data = %{data | task_run_id: run_id, transition_sessions: %{edge => expected}}

        assert {{:ok, ^expected}, []} =
                 QueryCounter.capture(fn ->
                   EntrySession.stop_bypass(data, source, destination)
                 end)
      end
    end

    property "completed conversation turns match a newest-first scan after each history change",
             ctx do
      steps = [
        create_step(ctx, "Source"),
        create_step(ctx, "Other", harness: "claude"),
        create_step(ctx, "ACP Antigravity",
          harness: "acp",
          config: %{"prompt" => "work", "agent_config" => %{"provider" => "antigravity"}}
        ),
        create_step(ctx, "ACP Vibe",
          harness: "acp",
          config: %{"prompt" => "work", "agent_config" => %{"provider" => "vibe"}}
        )
      ]

      command =
        tuple(
          {integer(0..1), integer(0..3), member_of([:new, :resume, :retry]),
           member_of(["completed", "failed"]), member_of([nil, "native"]),
           member_of([nil, "antigravity", "vibe"])}
        )

      check all(commands <- list_of(command, min_length: 1, max_length: 12), max_runs: 30) do
        runs = [create_task_run(ctx), create_task_run(ctx)]

        Enum.reduce(commands, [], fn {run_index, step_index, mode, status, native,
                                      reported_provider},
                                     history ->
          run = Enum.at(runs, run_index)
          step = Enum.at(steps, step_index)
          id = Ecto.UUID.generate()
          previous = Enum.find(history, &(&1.task_run_id == run.id and &1.step_id == step.id))
          root = model_root(mode, previous, id, history, run.id)

          if mode == :retry and match?(%{status: "failed"}, previous) do
            assert SessionBinding.retry(step, previous, id).conversation_root_execution_id == root
          end

          turn =
            Repo.insert!(%StepExecution{
              id: id,
              inserted_at: DateTime.add(~U[2026-01-01 00:00:00.000000Z], div(length(history), 3)),
              project_id: run.project_id,
              user_id: run.user_id,
              task_id: run.task_id,
              task_run_id: run.id,
              step_id: step.id,
              step_name: step.name,
              harness: step.harness,
              model_provider: reported_provider,
              config: step.config,
              status: status,
              native_session_id: native && "native-#{id}",
              conversation_root_execution_id: root
            })

          history = [turn | history]

          for source_run <- runs, source_step <- steps do
            expected = oracle_turn(history, source_run.id, source_step.id)

            actual = SessionBinding.fetch_latest_turn(run, source_run.id, source_step.id)
            assert actual == expected
            next_id = Ecto.UUID.generate()

            for destination <- steps, mode <- [:resume, :fork] do
              directive = %SessionDirective{mode: mode, step_id: source_step.id}

              assert SessionBinding.resolve_turn(destination, directive, actual, next_id) ==
                       oracle_resolution(expected, destination, directive, next_id)
            end
          end

          history
        end)
      end
    end

    test "a source run is invisible outside either tenant identifier", ctx do
      step = create_step(ctx, "Source")
      complete(dispatch!(ctx, step), "private")
      directive = Map.put(resume(step), "task_run_id", ctx.task_run.id)

      for field <- [:user_id, :project_id] do
        scope = Map.put(ctx.task_run, field, Ecto.UUID.generate())

        assert {:error, {:session_not_found, source}} =
                 SessionBinding.resolve(scope, step, directive, Ecto.UUID.generate())

        assert source == step.id
      end
    end

    test "without a directive starts a new conversation rooted at the execution", ctx do
      step = create_step(ctx, "Implement")

      assert {:ok, execution} = dispatch(ctx, step)

      assert %{
               conversation_root_execution_id: root,
               forked_from_execution_id: nil,
               resume_session_id: nil
             } = execution

      assert root == execution.id
      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: payload}
      assert payload.session == %{mode: "new"}
    end

    test "a new directive also starts a new conversation", ctx do
      step = create_step(ctx, "Implement")
      complete(dispatch!(ctx, step), "native-1")
      flush_broadcasts()

      assert {:ok, execution} = dispatch(ctx, step, %{"mode" => "new"})
      assert execution.conversation_root_execution_id == execution.id
      assert execution.resume_session_id == nil

      assert_receive %Phoenix.Socket.Broadcast{
        event: "run_step",
        payload: %{session: %{mode: "new"}}
      }
    end

    test "steps without a conversation send no session", ctx do
      step = create_step(ctx, "Transform", step_type: "execute")

      assert {:ok, execution} = dispatch(ctx, step)
      assert %{conversation_root_execution_id: nil, resume_session_id: nil} = execution
      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: payload}
      refute Map.has_key?(payload, :session)
    end

    test "resume follows the referenced step's conversation, including other steps' turns",
         ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B")
      c = create_step(ctx, "C")

      a1 = dispatch!(ctx, a)
      complete(a1, "native-a")

      b1 = dispatch!(ctx, b, resume(a))
      assert b1.resume_session_id == "native-a"
      assert b1.conversation_root_execution_id == a1.id
      complete(b1, "native-b")

      fail(dispatch!(ctx, b, resume(a)), "native-failed")
      complete(dispatch!(ctx, a, nil, create_task_run(ctx)), "native-other-run")
      flush_broadcasts()

      assert {:ok, c1} = dispatch(ctx, c, resume(a))
      assert %{resume_session_id: "native-b", forked_from_execution_id: nil} = c1
      assert c1.conversation_root_execution_id == a1.id

      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: payload}
      assert payload.session == %{mode: "resume", resume_id: "native-b"}
      refute payload.prompt =~ "native"
    end

    test "resuming the destination step continues its own latest turn",
         ctx do
      a = create_step(ctx, "A")
      complete(dispatch!(ctx, a), "native-1")
      complete(dispatch!(ctx, a, resume(a)), "native-2")

      assert {:ok, %{resume_session_id: "native-2"}} = dispatch(ctx, a, resume(a))
    end

    test "resume never falls back to an older conversation of the step", ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B")
      complete(dispatch!(ctx, a), "native-old")
      complete(dispatch!(ctx, a, %{"mode" => "new"}), nil)

      assert {:error, {:session_not_found, id}} = dispatch(ctx, b, resume(a))
      assert id == a.id
    end

    test "a retry continues the failed attempt's conversation without a directive", ctx do
      a = create_step(ctx, "A")
      a1 = dispatch!(ctx, a)
      complete(a1, "native-a")

      new = create_step(ctx, "New")
      fail(dispatch!(ctx, new, %{"mode" => "new"}), nil)
      assert {:ok, retried} = dispatch(ctx, new)
      assert retried.conversation_root_execution_id == retried.id
      assert %{resume_session_id: nil, forked_from_execution_id: nil} = retried

      resume = create_step(ctx, "Resume")
      fail(dispatch!(ctx, resume, resume(a)), "native-failed")
      flush_broadcasts()

      assert {:ok, retried} = dispatch(ctx, resume)
      assert retried.conversation_root_execution_id == a1.id
      assert %{resume_session_id: "native-a", forked_from_execution_id: nil} = retried

      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: payload}
      assert payload.session == %{mode: "resume", resume_id: "native-a"}

      fork = create_step(ctx, "Fork")
      fail(dispatch!(ctx, fork, fork(a)), nil)
      assert {:ok, retried} = dispatch(ctx, fork)
      assert retried.conversation_root_execution_id == retried.id
      assert %{resume_session_id: "native-a", forked_from_execution_id: forked_from} = retried
      assert forked_from == a1.id
    end

    test "only a failed latest execution of the same step is retried", ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B")
      complete(dispatch!(ctx, a), "native-a")
      fail(dispatch!(ctx, b, resume(a)), nil)

      assert {:ok, entered} = dispatch(ctx, a)
      assert entered.conversation_root_execution_id == entered.id
      assert entered.resume_session_id == nil
    end

    test "resume and fork fail without a completed execution and start nothing", ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B")

      for directive <- [resume(a), fork(a)] do
        run = create_task_run(ctx)
        _entry = dispatch!(ctx, a, nil, run)
        flush_broadcasts()

        assert {:error, {:session_not_found, id}} = dispatch(ctx, b, directive, run)
        assert id == a.id
      end

      assert Repo.aggregate(StepExecution, :count) == 2
      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}
    end

    test "fails when the conversation belongs to another harness", ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B", harness: "claude")
      a1 = dispatch!(ctx, a)
      complete(a1, "native-1")

      assert {:error, {:session_harness_mismatch, mismatch}} = dispatch(ctx, b, resume(a))
      assert mismatch == %{step_id: a.id, bound: a1.harness, step: "claude"}
    end

    test "resolves matching-provider acp resume/fork and rejects cross-provider acp at dispatch",
         ctx do
      acp_a =
        create_step(ctx, "ACP A",
          harness: "acp",
          config: %{"prompt" => "Step A", "agent_config" => %{"provider" => "antigravity"}}
        )

      acp_b =
        create_step(ctx, "ACP B",
          harness: "acp",
          config: %{"prompt" => "Step B", "agent_config" => %{"provider" => " Antigravity "}}
        )

      acp_vibe =
        create_step(ctx, "ACP Vibe",
          harness: "acp",
          config: %{"prompt" => "Step Vibe", "agent_config" => %{"provider" => "vibe"}}
        )

      a1 = dispatch!(ctx, acp_a)
      complete(a1, "acp-native-1")
      flush_broadcasts()

      # Same-provider ACP resume (resolved from rendered config.agent_config.provider when model_provider is nil).
      assert {:ok, b1} = dispatch(ctx, acp_b, resume(acp_a))
      assert b1.resume_session_id == "acp-native-1"
      assert b1.conversation_root_execution_id == a1.id
      assert b1.forked_from_execution_id == nil
      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: resume_payload}
      assert resume_payload.session == %{mode: "resume", resume_id: "acp-native-1"}

      # Same-provider ACP fork across a linked run (e.g. inter_workflow / child run).
      linked = create_task_run(ctx)

      assert {:ok, f1} =
               dispatch(ctx, acp_b, Map.put(fork(acp_a), "task_run_id", ctx.task_run.id), linked)

      assert f1.resume_session_id == "acp-native-1"
      assert f1.conversation_root_execution_id == f1.id
      assert f1.forked_from_execution_id == a1.id
      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: fork_payload}
      assert fork_payload.session == %{mode: "fork", resume_id: "acp-native-1"}

      # Cross-provider ACP continuation across a linked run fails at dispatch without broadcasting.
      cross_run = create_task_run(ctx)

      assert {:error, {:session_provider_mismatch, mismatch}} =
               dispatch(
                 ctx,
                 acp_vibe,
                 Map.put(fork(acp_a), "task_run_id", ctx.task_run.id),
                 cross_run
               )

      assert mismatch == %{
               step_id: acp_a.id,
               harness: "acp",
               bound: "antigravity",
               step: "vibe"
             }

      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}
    end

    test "fork roots a new conversation that later resumes keep apart from the source", ctx do
      a = create_step(ctx, "A")
      f = create_step(ctx, "F")
      g = create_step(ctx, "G")

      a1 = dispatch!(ctx, a)
      complete(a1, "native-a")
      flush_broadcasts()

      assert {:ok, f1} = dispatch(ctx, f, fork(a))
      assert f1.conversation_root_execution_id == f1.id
      assert f1.forked_from_execution_id == a1.id
      assert f1.resume_session_id == "native-a"

      assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: payload}
      assert payload.session == %{mode: "fork", resume_id: "native-a"}

      # A second fork of the same source while the first is still running.
      g1 = dispatch!(ctx, g, fork(a))
      assert %{forked_from_execution_id: forked_from, resume_session_id: "native-a"} = g1
      assert forked_from == a1.id

      complete(f1, "native-f")
      complete(g1, "native-g")

      assert {:ok, %{resume_session_id: "native-a"} = resumed_a} = dispatch(ctx, a, resume(a))
      assert resumed_a.conversation_root_execution_id == a1.id

      assert {:ok, %{resume_session_id: "native-f"} = resumed_f} = dispatch(ctx, f, resume(f))
      assert resumed_f.conversation_root_execution_id == f1.id

      assert {:ok, %{resume_session_id: "native-g"}} = dispatch(ctx, g, resume(g))
    end

    test "a directive naming a linked run continues that run's conversation", ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B")
      c = create_step(ctx, "C")
      previous = ctx.task_run

      a1 = dispatch!(ctx, a)
      complete(a1, "native-a")
      linked = create_task_run(ctx)

      b1 = dispatch!(ctx, b, Map.put(resume(a), "task_run_id", previous.id), linked)
      assert %{resume_session_id: "native-a", forked_from_execution_id: nil} = b1
      assert b1.conversation_root_execution_id == a1.id
      complete(b1, "native-b")

      # Later turns of the linked run resolve in the run itself.
      assert {:ok, c1} = dispatch(ctx, c, resume(b), linked)
      assert c1.resume_session_id == "native-b"
      assert c1.conversation_root_execution_id == a1.id

      forked = create_task_run(ctx)
      f1 = dispatch!(ctx, c, Map.put(fork(a), "task_run_id", previous.id), forked)
      assert %{resume_session_id: "native-a", forked_from_execution_id: forked_from} = f1
      assert forked_from == a1.id
      assert f1.conversation_root_execution_id == f1.id
    end

    test "without a linked run, another run's conversation is never found", ctx do
      a = create_step(ctx, "A")
      complete(dispatch!(ctx, a), "native-a")

      assert {:error, {:session_not_found, id}} =
               dispatch(ctx, a, resume(a), create_task_run(ctx))

      assert id == a.id
    end

    test "resume or fork into a step outside llm_inference fails and starts nothing", ctx do
      a = create_step(ctx, "A")
      transform = create_step(ctx, "Transform", step_type: "execute")

      for directive <- [resume(a), fork(a)] do
        run = create_task_run(ctx)
        entry = dispatch!(ctx, a, nil, run)
        complete(entry, "native-a")
        flush_broadcasts()

        assert {:error, {:session_requires_llm_inference, id}} =
                 dispatch(ctx, transform, directive, run)

        assert id == transform.id
      end

      assert Repo.aggregate(StepExecution, :count) == 2
      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}
    end

    test "reusing an active execution keeps its pinned resume id", ctx do
      a = create_step(ctx, "A")
      b = create_step(ctx, "B")

      complete(dispatch!(ctx, a), "native-1")
      active = dispatch!(ctx, b, resume(a))
      assert active.resume_session_id == "native-1"

      assert {:ok, reused} =
               ExecutionDispatcher.create_and_dispatch(ctx.task, b, ctx.task_run, nil,
                 reuse_active: true,
                 active_execution: active,
                 session: fork(a)
               )

      assert reused.id == active.id

      assert %{resume_session_id: "native-1", forked_from_execution_id: nil} =
               Repo.get!(StepExecution, active.id)
    end
  end

  # New and retried root attempts start at themselves. A continued turn joins
  # an existing conversation; retries of those turns keep the pinned root.
  defp model_root(
         :retry,
         %{status: "failed", id: prior, conversation_root_execution_id: root},
         id,
         _,
         _
       ),
       do: if(root == prior, do: id, else: root)

  defp model_root(:resume, _, id, history, run_id) do
    case Enum.find(
           history,
           &(&1.task_run_id == run_id and &1.status == "completed" and &1.native_session_id)
         ) do
      nil -> id
      source -> source.conversation_root_execution_id
    end
  end

  defp model_root(_, _, id, _, _), do: id

  defp oracle_turn(history, run_id, step_id) do
    completed =
      history
      |> Enum.filter(&(&1.task_run_id == run_id and &1.status == "completed"))
      |> Enum.sort_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, :desc)

    with %{conversation_root_execution_id: root} <- Enum.find(completed, &(&1.step_id == step_id)),
         %{} = turn <-
           Enum.find(
             completed,
             &(&1.conversation_root_execution_id == root and &1.native_session_id)
           ) do
      provider =
        oracle_normalize_provider(turn.model_provider) ||
          oracle_normalize_provider(get_in(turn.config && turn.config.agent_config, ["provider"]))

      %{
        id: turn.id,
        harness: turn.harness,
        native_session_id: turn.native_session_id,
        root: root,
        provider: provider
      }
    end
  end

  defp oracle_resolution(nil, _step, directive, _id),
    do: {:error, {:session_not_found, directive.step_id}}

  defp oracle_resolution(turn, step, directive, _id) when turn.harness != step.harness,
    do:
      {:error,
       {:session_harness_mismatch,
        %{bound: turn.harness, step: step.harness, step_id: directive.step_id}}}

  defp oracle_resolution(turn, %{harness: "acp"} = step, directive, id) do
    step_provider =
      oracle_normalize_provider(get_in(step.config && step.config.agent_config, ["provider"]))

    if turn.provider == step_provider do
      oracle_continuation(turn, directive, id)
    else
      {:error,
       {:session_provider_mismatch,
        %{step_id: directive.step_id, harness: "acp", bound: turn.provider, step: step_provider}}}
    end
  end

  defp oracle_resolution(turn, _step, directive, id),
    do: oracle_continuation(turn, directive, id)

  defp oracle_continuation(turn, directive, id) do
    {root, fork} = if directive.mode == :resume, do: {turn.root, nil}, else: {id, turn.id}

    {:ok,
     %{
       conversation_root_execution_id: root,
       forked_from_execution_id: fork,
       resume_session_id: turn.native_session_id
     }}
  end

  defp oracle_normalize_provider(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp oracle_normalize_provider(_), do: nil

  defp resume(step), do: %{"mode" => "resume", "step_id" => step.id}
  defp fork(step), do: %{"mode" => "fork", "step_id" => step.id}

  defp setup_context(_) do
    user = Sacrum.OrchestratorFixtures.create_user()
    project = Sacrum.OrchestratorFixtures.create_project(user)
    {:ok, workflow} = Accounts.Workflows.insert(user.id, project.id, %{name: "Sessions"})
    {:ok, daemon, bootstrap} = Sacrum.Repo.Daemons.create(user.id)

    {:ok, _daemon, _reconnect} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap)

    {:ok, task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Session task",
        level: "ticket",
        workspace: %{daemon_id: daemon.id, worktree_path: "/tmp/session-binding"}
      })

    # A workflow needs a step before it can be assigned.
    _first = create_step(%{user: user, project: project, workflow: workflow}, "First")
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)
    task = Sacrum.Repo.Tasks.preload_for_rendering(task)

    daemon_id = Task.workspace_daemon(task)
    :ok = connect_daemon(daemon_id, user.id)
    :ok = Phoenix.PubSub.subscribe(Sacrum.PubSub, "daemon:#{daemon_id}")

    ctx = %{user: user, project: project, workflow: workflow, task: task}
    Map.put(ctx, :task_run, create_task_run(ctx))
  end

  defp create_task_run(ctx) do
    {:ok, task_run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :queued})

    task_run
  end

  defp create_step(ctx, name, opts \\ []) do
    attrs =
      case opts[:step_type] do
        "execute" ->
          %{
            "step_type" => "execute",
            "config" => %{"script" => "output", "output_schema" => %{"type" => "object"}}
          }

        nil ->
          %{"config" => opts[:config] || @config}
      end
      |> Map.merge(%{
        "name" => name,
        "step_order" => System.unique_integer([:positive]),
        "workflow_id" => ctx.workflow.id,
        "project_id" => ctx.project.id
      })
      |> workflow_step_attrs()

    attrs = if harness = opts[:harness], do: Map.put(attrs, "harness", harness), else: attrs
    {:ok, step} = Accounts.WorkflowSteps.insert(ctx.user.id, attrs)
    Repo.preload(step, :workflow)
  end

  defp dispatch(ctx, step, directive \\ nil, task_run \\ nil) do
    ExecutionDispatcher.create_and_dispatch(ctx.task, step, task_run || ctx.task_run, nil,
      session: directive
    )
  end

  defp dispatch!(ctx, step, directive \\ nil, task_run \\ nil) do
    {:ok, execution} = dispatch(ctx, step, directive, task_run)
    execution
  end

  defp complete(execution, native_session_id),
    do: report(execution, "completed", native_session_id)

  defp fail(execution, native_session_id), do: report(execution, "failed", native_session_id)

  # The daemon reports the native id through updateStepExecution.
  defp report(execution, status, native_session_id) do
    {:ok, updated} =
      Accounts.StepExecutions.update(execution, %{
        status: status,
        native_session_id: native_session_id
      })

    updated
  end

  defp flush_broadcasts do
    receive do
      %Phoenix.Socket.Broadcast{} -> flush_broadcasts()
    after
      0 -> :ok
    end
  end
end
