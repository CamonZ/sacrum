defmodule Sacrum.Orchestrator.ResumeOrNewTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures
  import Sacrum.HumanInputFixtures

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator
  alias Sacrum.Orchestrator.{EntrySession, ExecutionDispatcher, FSMData, SessionBinding}
  alias Sacrum.Orchestrator.Routing.HumanInput
  alias Sacrum.Repo.Schemas.{StepTransition, TaskRun}
  alias Sacrum.Routing.{RouteConfig, SessionDirective}

  @session %{"mode" => "resume_or_new"}

  test "rules and defaults round trip inferred and explicit sources" do
    id = Ecto.UUID.generate()
    target = %{"type" => "intra_workflow", "step_id" => id}
    explicit = Map.put(@session, "step_id", Ecto.UUID.generate())

    config = %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => "a",
          "when" => %{"ref" => "task.level", "op" => "eq", "value" => "ticket"},
          "transition" => target,
          "session" => @session
        }
      ],
      "default" => %{"transition" => target, "session" => explicit}
    }

    assert {:ok, %{rules: [rule], default: default}} = RouteConfig.decode(config)
    assert SessionDirective.encode(rule.session) == @session
    assert SessionDirective.entry(rule.session, id).step_id == id
    assert SessionDirective.encode(default.session) == explicit

    assert {:error, %{path: "$.default.session.step_id"}} =
             RouteConfig.decode(put_in(config, ["default", "session", "step_id"], "bad"))
  end

  test "human intervention enters a fresh conversation through a saved edge" do
    ctx = setup_human_input_workflow([])
    edge = Repo.get_by!(StepTransition, from_step_id: ctx.human_step.id)
    {:ok, _} = Accounts.StepTransitions.delete(edge)
    attrs = Map.take(edge, [:from_step_id, :to_step_id, :project_id])

    assert {:error, _} =
             Accounts.StepTransitions.insert(
               ctx.user.id,
               Map.put(attrs, :session, Map.put(@session, "step_id", ctx.human_step.id))
             )

    assert {:ok, saved} =
             Accounts.StepTransitions.insert(ctx.user.id, Map.put(attrs, :session, @session))

    assert Repo.get!(StepTransition, saved.id).session == @session
    subscribe_to_dispatch(ctx.task)
    gate = park_at_gate(ctx)
    assert {:ok, _} = HumanInput.resume(ctx.user.id, gate.id, %{approved: true})

    assert_receive %Phoenix.Socket.Broadcast{
                     event: "run_step",
                     payload: %{session: %{mode: "new"}}
                   },
                   3000

    [_, execution] = executions_for_task(ctx.task.id)
    assert execution.conversation_root_execution_id == execution.id
    assert {:ok, :stopped} = Orchestrator.stop(ctx.task.id)
  end

  describe "dispatch" do
    setup do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      [a, b, c] =
        for {name, i} <- Enum.with_index(["Implement", "Review", "Continue"], 1) do
          create_step(user, workflow, %{name: name, step_order: i, harness: "codex"})
          |> Repo.preload(:workflow)
        end

      task =
        create_task(user, project, workflow)
        |> Sacrum.TestWorkspace.assign_workspace(user.id)
        |> Repo.Tasks.preload_for_rendering()

      subscribe_to_dispatch(task)

      %{
        a: a,
        b: b,
        c: c,
        task: task,
        user: user,
        run: create_task_run(user, task, %{status: :queued})
      }
    end

    test "independent roles follow their own latest turn including explicit continuation", ctx do
      a = dispatch(ctx, ctx.a, ctx.a, nil, "a1")
      b = dispatch(ctx, ctx.b, ctx.b, nil, "b1")
      assert dispatch(ctx, ctx.a, ctx.a, "a1", "a2").conversation_root_execution_id == a.id
      assert dispatch(ctx, ctx.b, ctx.b, "b1", "b2").conversation_root_execution_id == b.id
      assert dispatch(ctx, ctx.c, ctx.a, "a2", "c").conversation_root_execution_id == a.id
      assert dispatch(ctx, ctx.a, ctx.a, "c", "a3").conversation_root_execution_id == a.id
    end

    test "failed only, prior run, strict absence and invalid links", ctx do
      source = ctx.a.id

      assert {:error, {:session_not_found, ^source}} =
               SessionBinding.resolve(
                 ctx.run,
                 ctx.a,
                 %{"mode" => "resume", "step_id" => source},
                 Ecto.UUID.generate()
               )

      dispatch(ctx, ctx.a, ctx.a, nil, "failed", "failed")
      dispatch(ctx, ctx.a, ctx.a, nil, "saved")
      {:ok, _} = Accounts.TaskRuns.update(ctx.run, %{status: :completed})
      run = create_task_run(ctx.user, ctx.task, %{status: :queued})

      for link <- [ctx.run.id, Ecto.UUID.generate()] do
        assert {:error, {:session_not_found, ^source}} =
                 SessionBinding.resolve(
                   run,
                   ctx.a,
                   Map.merge(@session, %{"step_id" => source, "task_run_id" => link}),
                   Ecto.UUID.generate()
                 )
      end

      dispatch(%{ctx | run: run}, ctx.a, ctx.a, nil, "fresh")
    end

    test "missing native id and provider loss cannot start over", ctx do
      dispatch(ctx, ctx.a, ctx.a, nil, nil)
      assert {:error, {:session_not_found, _}} = resolve(ctx, ctx.a)
      dispatch(ctx, ctx.b, ctx.b, nil, "saved")
      failed = dispatch(ctx, ctx.b, ctx.b, "saved", nil, "failed")

      assert SessionBinding.retry(ctx.b, failed, Ecto.UUID.generate()).resume_session_id ==
               "saved"

      assert {:ok, %{resume_session_id: "saved"}} = resolve(ctx, ctx.b)
      assert {:error, {:session_harness_mismatch, _}} = resolve(ctx, %{ctx.b | harness: "claude"})
    end

    test "only the stop boundary recorded on this run authorizes linked history", ctx do
      dispatch(ctx, ctx.a, ctx.a, nil, "linked")
      stop = Ecto.UUID.generate()

      {:ok, _} =
        Accounts.TaskRuns.update(ctx.run, %{
          status: :completed,
          outcome_kind: "run_boundary",
          outcome_context: %{"reason" => "stop_step", "step_id" => stop}
        })

      run = create_task_run(ctx.user, ctx.task, %{status: :queued})
      directive = %SessionDirective{mode: :resume_or_new, step_id: ctx.a.id}

      data = %FSMData{
        user_id: ctx.user.id,
        project_id: ctx.task.project_id,
        task: ctx.task,
        task_run_id: run.id,
        transition_sessions: %{{stop, ctx.a.id} => directive}
      }

      assert {:error, {:session_not_found, _}} =
               EntrySession.stop_bypass(
                 %{data | task_run_id: nil},
                 stop,
                 ctx.a.id
               )

      assert {:ok, linked} = EntrySession.stop_bypass(data, stop, ctx.a.id)
      assert linked.task_run_id == ctx.run.id

      run =
        run
        |> TaskRun.entry_session_changeset(SessionDirective.encode(linked))
        |> Repo.update!()

      assert {:ok, %{resume_session_id: "linked"}} =
               SessionBinding.resolve(run, ctx.a, linked, Ecto.UUID.generate())

      assert {:error, {:session_not_found, _}} =
               SessionBinding.resolve(
                 run,
                 ctx.a,
                 %{linked | step_id: ctx.b.id},
                 Ecto.UUID.generate()
               )

      absent = %{linked | step_id: ctx.b.id}

      run =
        run |> TaskRun.entry_session_changeset(SessionDirective.encode(absent)) |> Repo.update!()

      next = Ecto.UUID.generate()

      assert {:ok, %{resume_session_id: nil, conversation_root_execution_id: ^next}} =
               SessionBinding.resolve(run, ctx.b, absent, next)
    end

    test "invalid scope, blank native IDs and lookup errors fail closed", ctx do
      directive = %SessionDirective{mode: :resume_or_new, step_id: ctx.a.id}

      for key <- [:user_id, :project_id, :task_id] do
        scope = Map.put(ctx.run, key, Ecto.UUID.generate())

        assert {:error, {:session_not_found, _}} =
                 SessionBinding.resolve(scope, ctx.a, directive, Ecto.UUID.generate())
      end

      acp = %{ctx.a | harness: "acp", config: %{agent_config: %{"provider" => "a"}}}
      source = %{root: ctx.a.id, harness: "acp", provider: "b", native_session_id: "native"}

      for observation <- [source, {:absent, Map.take(source, [:harness, :provider])}] do
        assert {:error, {:session_provider_mismatch, _}} =
                 SessionBinding.resolve_turn(acp, directive, observation, Ecto.UUID.generate())
      end

      for obs <- [nil, :unauthorized, %{root: ctx.a.id, native_session_id: "   "}] do
        assert {:error, {:session_not_found, _}} =
                 SessionBinding.resolve_turn(ctx.a, directive, obs, Ecto.UUID.generate())
      end

      assert {:error, {:session_lookup_failed, _}} =
               SessionBinding.resolve_turn(ctx.a, directive, :lookup_failed, Ecto.UUID.generate())
    end
  end

  defp resolve(ctx, step),
    do:
      SessionBinding.resolve(
        ctx.run,
        step,
        Map.put(@session, "step_id", step.id),
        Ecto.UUID.generate()
      )

  defp dispatch(ctx, step, source, expected, native, status \\ "completed") do
    {:ok, execution} =
      ExecutionDispatcher.create_and_dispatch(ctx.task, step, ctx.run, nil,
        session: Map.put(@session, "step_id", source.id)
      )

    assert execution.resume_session_id == expected
    assert_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: %{session: wire}}

    if expected do
      assert wire == %{mode: "resume", resume_id: expected}
    else
      assert wire == %{mode: "new"}
      assert execution.conversation_root_execution_id == execution.id
    end

    {:ok, updated} =
      Accounts.StepExecutions.update(execution, %{status: status, native_session_id: native})

    updated
  end
end
