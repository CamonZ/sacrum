defmodule Sacrum.Tasks.ExecutionCompatibilityTest do
  use Sacrum.DataCase, async: false

  import Phoenix.ChannelTest
  import Sacrum.OrchestratorFixtures, except: [create_task: 3]
  @endpoint SacrumWeb.Endpoint

  alias Sacrum.{Accounts, DaemonConnectionRegistry}
  alias Sacrum.Orchestrator.{ExecutionDispatcher, Scheduler, TaskRunPlacement}
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo.ProjectLocations
  alias Sacrum.Repo.Schemas.DaemonReport
  alias Sacrum.Tasks.Placement

  @acp %{"provider" => "antigravity_wf", "harness" => "acp"}
  @other_acp %{"provider" => "vibe", "harness" => "acp"}
  @codex %{"provider" => "openai", "harness" => "codex"}
  @claude %{"provider" => "anthropic", "harness" => "claude"}

  setup do
    user = create_user()
    project = create_project(user)
    ctx = %{user: user, project: project}
    [first, second] = Enum.sort_by([enroll(ctx), enroll(ctx)], & &1.id)
    Map.merge(ctx, %{first: first, second: second})
  end

  describe "choosing a machine" do
    test "a preparation step followed by a named ACP profile excludes another profile", ctx do
      online(ctx, ctx.first, [@other_acp])
      online(ctx, ctx.second, [@acp])
      task = task(ctx, workflow(ctx, [execute(), acp()]))

      assert {:ok, run} = Root.get_or_create(task)
      assert run.actual_daemon_id == ctx.second.id
    end

    test "only the exact combination is accepted", ctx do
      fast = agent("codex", %{"provider" => "local", "model" => "fast"})
      default = agent("codex", %{"provider" => "local"})
      builtin = agent("codex", %{})
      local = %{"provider" => "local", "harness" => "codex"}
      upstream = agent("codex", %{"model" => "x", "codex_model_provider" => "azure"})
      jev = structured("typesafe", "typesafe", "jev-latest")
      typesafe = %{"provider" => "typesafe", "harness" => "typesafe"}
      inference_only = %{"operations" => ["llm_inference"]}

      for {step, entry, problem} <- [
            {fast, %{local | "harness" => "claude"}, "missing"},
            {fast, Map.put(local, "models", ["fast", "slow"]), nil},
            {fast, Map.put(local, "models", ["slow"]), "model_unsupported"},
            {fast, local, nil},
            {default, Map.put(local, "models", ["slow"]), nil},
            {default, @codex, "missing"},
            {builtin, @codex, nil},
            {builtin, local, "missing"},
            {agent("claude", %{}), @claude, nil},
            {upstream, Map.put(@codex, "models", ["gpt"]), nil},
            {acp(), Map.put(@acp, "status", "unavailable"), "unavailable"},
            {acp(), Map.put(@acp, "status", "unknown"), "unknown"},
            {jev, typesafe, nil},
            {jev, Map.merge(typesafe, inference_only), "operation_unsupported"},
            {jev, Map.put(typesafe, "models", ["jev-1"]), "model_unsupported"}
          ] do
        online(ctx, ctx.first, [entry])
        task = task(ctx, workflow(ctx, [step]))

        assert problems(task, ctx.first) == List.wrap(problem), inspect({step, entry})
      end
    end

    test "one machine must cover every harness on the way", ctx do
      task = task(ctx, workflow(ctx, [agent("codex", %{}), agent("claude", %{}), acp()]))
      online(ctx, ctx.first, [@codex, @acp])
      online(ctx, ctx.second, [@claude, @acp])
      assert {:error, {:missing_execution_profile, [step]}} = Root.get_or_create(task)
      assert step.provider in ["anthropic", "openai"]

      online(ctx, ctx.second, [@codex, @claude, @acp])
      assert {:ok, %{actual_daemon_id: id}} = Root.get_or_create(task)
      assert id == ctx.second.id
    end

    test "a branch does not exclude a machine but the one covering it is preferred", ctx do
      task = task(ctx, branching(ctx, [acp()], [agent("codex", %{})]))

      online(ctx, ctx.first, [@codex])
      assert problems(task, ctx.first) == []

      online(ctx, ctx.second, [@codex, @acp])
      assert [%{daemon: %{id: id}}, _] = Placement.explain(task)
      assert id == ctx.second.id

      online(ctx, ctx.first, [@claude])
      assert problems(task, ctx.first) == ["missing", "missing"]
    end

    test "a step behind a loop is still required", ctx do
      workflow = create_workflow(ctx.user, ctx.project)
      work = step(ctx, workflow, agent("codex", %{}))
      final = step(ctx, workflow, acp())
      route = step(ctx, workflow, %{"step_type" => "route"})
      for {from, to} <- [{work, route}, {route, work}, {route, final}], do: link(ctx, from, to)
      configure(route, [{:step, work.id}, {:step, final.id}])
      task = task(ctx, start(workflow, work))

      online(ctx, ctx.first, [@codex])
      assert [%{step_id: id}] = blocking(task, ctx.first)
      assert id == final.id
    end

    test "a transition to another workflow is followed, including back again", ctx do
      source = create_workflow(ctx.user, ctx.project)
      target = create_workflow(ctx.user, ctx.project, %{name: "Delivery"})
      prepare = step(ctx, source, execute())
      out = step(ctx, source, %{"step_type" => "route"})
      deliver = step(ctx, target, acp())
      back = step(ctx, target, %{"step_type" => "route"})
      link(ctx, prepare, out)
      link(ctx, deliver, back)
      source = start(source, prepare)
      target = start(target, deliver)

      for {from, to} <- [{source, target}, {target, source}] do
        {:ok, _} =
          Accounts.WorkflowTransitions.insert(ctx.user.id, %{
            from_workflow_id: from.id,
            to_workflow_id: to.id,
            project_id: ctx.project.id
          })
      end

      configure(out, [{:workflow, target.id}])
      configure(back, [{:workflow, source.id}])
      task = task(ctx, source)

      online(ctx, ctx.first, [@codex])
      assert [%{workflow_name: "Delivery", step_id: id}] = blocking(task, ctx.first)
      assert id == deliver.id

      online(ctx, ctx.first, [@acp])
      assert blocking(task, ctx.first) == []
    end

    test "children sharing the workspace count and independent tickets do not", ctx do
      epic = task(ctx, workflow(ctx, [%{"step_type" => "wait_children"}]), %{level: "epic"})
      waiting = workflow(ctx, [%{"step_type" => "wait_children"}])
      ticket = task(ctx, waiting, %{level: "ticket", parent_id: epic.id})
      leaf = task(ctx, workflow(ctx, [acp()]), %{level: "task", parent_id: ticket.id})
      online(ctx, ctx.first, [@codex])

      id = leaf.id
      assert blocking(epic, ctx.first) == []
      assert [%{task_id: ^id}] = blocking(ticket, ctx.first)

      with_root_affinity(fn ->
        assert [%{task_id: ^id}] = blocking(epic, ctx.first)

        Repo.update!(Ecto.Changeset.change(leaf, completed_at: DateTime.utc_now()))
        assert blocking(epic, ctx.first) == []
      end)
    end

    test "a pin is never replaced by a machine that fits", ctx do
      online(ctx, ctx.first, [@other_acp])
      online(ctx, ctx.second, [@acp])
      pin = %{pinned_location_id: ctx.first.location_id}
      task = task(ctx, workflow(ctx, [acp()]), pin)

      assert {:error, {:missing_execution_profile, [%{problem: "missing"}]}} =
               Root.get_or_create(task)

      assert Repo.reload!(task).workspace == nil
    end

    test "expired evidence counts as missing", ctx do
      online(ctx, ctx.first, [@acp], age: 91)
      assert problems(task(ctx, workflow(ctx, [acp()])), ctx.first) == ["stale"]
    end
  end

  describe "daemons without the report" do
    test "keep their order and are only used after a verified machine", ctx do
      legacy(ctx, ctx.first)
      legacy(ctx, ctx.second)
      task = task(ctx, workflow(ctx, [acp()]))
      assert for(row <- Placement.explain(task), do: row.daemon.id) == ids(ctx)

      online(ctx, ctx.second, [@acp])
      assert [%{daemon: %{id: id}}, %{reason: nil}] = Placement.explain(task)
      assert id == ctx.second.id

      plain = task(ctx, workflow(ctx, [execute()]))
      assert for(row <- Placement.explain(plain), do: row.daemon.id) == ids(ctx)
    end

    test "still need the provider names of later steps in capability projects", ctx do
      {:ok, _} = Accounts.Projects.update(ctx.project, %{require_capabilities: true})
      task = task(ctx, workflow(ctx, [execute(), acp()]))

      legacy(ctx, ctx.first, %{"vibe" => true})
      legacy(ctx, ctx.second, %{"antigravity_wf" => true})

      assert [%{reason: nil}, %{reason: :missing_capability, unmet: unmet}] =
               Enum.sort_by(Placement.explain(task), &(&1.reason != nil))

      assert unmet == ["provider:antigravity_wf"]

      online(ctx, ctx.second, [@other_acp])
      decisions = Map.new(Placement.explain(task), &{&1.daemon.id, &1.reason})
      assert decisions[ctx.second.id] == :missing_execution_profile
    end

    test "a daemon that announced the report has nothing ready before it arrives", ctx do
      task = task(ctx, workflow(ctx, [acp()]))
      channel = join_daemon(ctx.first, %{"inference_version" => 1})
      assert problems(task, ctx.first) == ["missing"]

      report = %{"inference" => evidence([@acp])}
      assert_reply push(channel, "report", report), :ok, %{inference_version: 1}
      assert problems(task, ctx.first) == []

      assert_reply push(channel, "heartbeat", %{}), :ok, reply
      refute Map.has_key?(reply, :inference_version)
      assert problems(task, ctx.first) == []
    end
  end

  describe "dispatch" do
    setup ctx do
      SacrumWeb.Endpoint.subscribe("daemon:" <> ctx.first.id)
      online(ctx, ctx.first, [@acp])
      workflow = workflow(ctx, [acp()])
      task = task(ctx, workflow)
      {:ok, run} = Root.get_or_create(task)
      [step] = Repo.preload(workflow, :workflow_steps).workflow_steps
      %{task: Repo.reload!(task), run: run, step: step}
    end

    test "credentials revoked after assignment hold the run on its machine", ctx do
      online(ctx, ctx.first, [Map.put(@acp, "status", "unavailable")])
      online(ctx, ctx.second, [@acp])

      assert {:error, :stale_dispatch} = dispatch(ctx)
      assert executions_for_task(ctx.task.id) == []

      assert {:error, {:missing_execution_profile, _}} =
               Scheduler.schedule_task_run(ctx.task.id, ctx.run.id)

      assert %{status: :queued, actual_daemon_id: owner} = Repo.reload!(ctx.run)
      assert owner == ctx.first.id
      step_id = ctx.step.id

      assert %{
               "code" => "missing_execution_profile",
               "category" => "MISSING_EVIDENCE",
               "automaticRetry" => true,
               "blockingSteps" => [
                 %{
                   "stepId" => ^step_id,
                   "harness" => "acp",
                   "provider" => "antigravity_wf",
                   "problem" => "unavailable"
                 }
               ]
             } = diagnosis(ctx)

      recorded = Repo.reload!(ctx.run)
      Scheduler.schedule_task_run(ctx.task.id, ctx.run.id)
      assert Repo.reload!(ctx.run) == recorded
      refute_received %Phoenix.Socket.Broadcast{event: "run_step"}

      online(ctx, ctx.first, [@acp])
      assert {:ok, _} = dispatch(ctx)
      assert_received %Phoenix.Socket.Broadcast{event: "run_step"}
    end

    test "an edited step is checked as stored and as loaded by the run", ctx do
      edited = %{"harness" => "codex", "config" => %{"agent_config" => %{}}}
      {:ok, step} = Accounts.WorkflowSteps.update(ctx.step, edited)

      assert {:error, {:missing_execution_profile, [%{harness: "codex"}]}} =
               TaskRunPlacement.resolve_admission_options(ctx.task, ctx.run)

      assert {:error, :stale_dispatch} = dispatch(%{ctx | step: step})

      online(ctx, ctx.first, [@codex])
      assert {:error, :stale_dispatch} = dispatch(ctx)
      refute_received %Phoenix.Socket.Broadcast{event: "run_step"}
    end

    test "an unacknowledged attempt waits for evidence and accepted work continues", ctx do
      assert {:ok, execution} = dispatch(ctx)
      assert_received %Phoenix.Socket.Broadcast{event: "run_step"}
      online(ctx, ctx.first, [@codex])

      assert {:error, :stale_dispatch} = dispatch(ctx)
      assert Repo.reload!(execution).status == "started"
      assert Repo.reload!(ctx.run).status == :executing
      refute_received %Phoenix.Socket.Broadcast{event: "run_step"}

      admit = fn -> TaskRunPlacement.resolve_admission_options(ctx.task, ctx.run) end
      assert {:error, {:missing_execution_profile, _}} = admit.()

      {:ok, _} = Accounts.StepExecutions.update(execution, %{status: "in_progress"})
      assert {:ok, _, _} = admit.()
    end

    test "a reconnecting daemon receives pending work only once it can run it", ctx do
      assert {:ok, %{id: id}} = dispatch(ctx)
      DaemonConnectionRegistry.unregister(ctx.first.id)
      channel = join_daemon(ctx.first, %{"inference_version" => 1})

      for entry <- [@other_acp, Map.put(@acp, "models", ["only"])] do
        assert_reply push(channel, "report", %{"inference" => evidence([entry])}), :ok

        if entry == @other_acp,
          do: refute_push("run_step", _),
          else: assert_push("run_step", %{id: ^id})
      end
    end
  end

  test "the owner reads the blocking step and runWorkflow names it", ctx do
    online(ctx, ctx.first, [@other_acp])
    workflow = workflow(ctx, [execute(), Map.put(acp(), "name", "Implement")])
    task = task(ctx, workflow)
    workflow_id = workflow.id

    query = """
    { placementDecisions(taskId: "#{task.id}") {
      reason unmet blockingSteps { workflowId workflowName stepName operation model problem }
    } }
    """

    assert [
             %{
               "reason" => "missing_execution_profile",
               "unmet" => ["harness:acp provider:antigravity_wf"],
               "blockingSteps" => [
                 %{
                   "workflowId" => ^workflow_id,
                   "stepName" => "Implement",
                   "operation" => "llm_inference",
                   "model" => nil,
                   "problem" => "missing"
                 }
               ]
             },
             %{"reason" => "daemon_unavailable", "blockingSteps" => []}
           ] = graphql(ctx, query)[:data]["placementDecisions"]

    assert [%{message: message}] =
             graphql(ctx, ~s(mutation { runWorkflow(taskId: "#{task.id}"\) { id } }))[:errors]

    assert message =~ ~s(step "Implement")
    assert message =~ "harness:acp provider:antigravity_wf (missing)"
  end

  defp enroll(ctx) do
    {:ok, daemon, token} = Accounts.Daemons.create(ctx.user.id)

    {:ok, daemon, pair} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

    {:ok, %{credential: credential}} =
      Repo.Daemons.authenticate_access(daemon.id, pair.access_token)

    {:ok, row} = ProjectLocations.set(ctx.user.id, ctx.project.id, daemon.location_id, true)

    {:ok, _} =
      ProjectLocations.observe(daemon, ctx.project.id, row.generation, %{
        ready: true,
        revision: String.duplicate("a", 40),
        sequence: 1
      })

    %{
      id: daemon.id,
      location_id: daemon.location_id,
      credential_id: credential.id,
      token: pair.access_token
    }
  end

  defp ids(ctx), do: [ctx.first.id, ctx.second.id]

  defp online(ctx, daemon, entries, opts \\ []) do
    register(ctx, daemon, %{"inference" => evidence(entries)}, opts[:age] || 0)
  end

  defp legacy(ctx, daemon, providers \\ %{}), do: register(ctx, daemon, %{}, 0, providers)

  defp register(ctx, daemon, report, age, providers \\ %{}) do
    capabilities = %{"tools" => %{"git" => true}, "providers" => providers}

    {:ok, report} =
      DaemonReport.parse(Map.merge(%{"os" => "linux", "capabilities" => capabilities}, report))

    now = DateTime.add(DateTime.utc_now(), -age)
    DaemonConnectionRegistry.unregister(daemon.id)

    :ok =
      DaemonConnectionRegistry.register(daemon.id, %{
        user_id: ctx.user.id,
        credential_id: daemon.credential_id,
        metrics: DaemonReport.merge_metrics(report, nil, false, now)
      })
  end

  defp evidence(entries) do
    defaults = %{
      "status" => "ready",
      "operations" => ["llm_inference", "structured_inference"]
    }

    %{
      "version" => 1,
      "ttl_seconds" => 90,
      "entries" => Enum.map(entries, &Map.merge(defaults, &1))
    }
  end

  defp join_daemon(daemon, params) do
    {:ok, socket} =
      connect(SacrumWeb.UserSocket, %{"daemon_id" => daemon.id, "access_token" => daemon.token})

    {:ok, _, channel} = subscribe_and_join(socket, "daemon:" <> daemon.id, params)
    channel
  end

  defp agent(harness, agent_config) do
    # The fixture's default model would otherwise constrain every step.
    agent_config = Map.put_new(agent_config, "model", nil)
    %{"harness" => harness, "config" => %{"agent_config" => agent_config}}
  end

  defp acp, do: agent("acp", %{"provider" => "antigravity_wf"})

  defp execute do
    schema = %{"type" => "object", "properties" => %{}}

    %{
      "step_type" => "execute",
      "config" => %{"version" => 1, "script" => "return {}", "output_schema" => schema}
    }
  end

  defp structured(harness, provider, model) do
    %{
      "step_type" => "structured_inference",
      "harness" => harness,
      "config" => %{
        "provider" => provider,
        "model" => model,
        "state" => "text",
        "questions" => %{"ok" => %{"type" => "noul", "instructions" => "Is it?"}}
      }
    }
  end

  defp workflow(ctx, steps) do
    workflow = create_workflow(ctx.user, ctx.project)
    steps = Enum.map(steps, &step(ctx, workflow, &1))
    steps |> Enum.chunk_every(2, 1, :discard) |> Enum.each(fn [a, b] -> link(ctx, a, b) end)
    start(workflow, hd(steps))
  end

  defp branching(ctx, left, right) do
    workflow = create_workflow(ctx.user, ctx.project)
    prepare = step(ctx, workflow, execute())
    route = step(ctx, workflow, %{"step_type" => "route"})
    targets = Enum.map(left ++ right, &step(ctx, workflow, &1))
    link(ctx, prepare, route)
    Enum.each(targets, &link(ctx, route, &1))
    configure(route, Enum.map(targets, &{:step, &1.id}))
    start(workflow, prepare)
  end

  defp step(ctx, workflow, attrs), do: create_step(ctx.user, workflow, attrs)
  defp link(ctx, from, to), do: create_transition(ctx.user, from, to)

  # Authoring validation needs typed predecessors, which these graphs leave out.
  defp start(workflow, step),
    do: Repo.update!(Ecto.Changeset.change(workflow, initial_step_id: step.id))

  defp configure(route, [default | rules]) do
    config = %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" =>
        for {target, n} <- Enum.with_index(rules ++ [default]) do
          %{
            "id" => "r#{n}",
            "when" => %{"ref" => "task.tags", "op" => "contains", "value" => "t#{n}"},
            "transition" => transition(target)
          }
        end,
      "default" => %{"transition" => transition(default)}
    }

    route
    |> Ecto.Changeset.change(config: %{route.config | route_config: config})
    |> Repo.update!()
  end

  defp transition({:step, id}), do: %{"type" => "intra_workflow", "step_id" => id}
  defp transition({:workflow, id}), do: %{"type" => "inter_workflow", "workflow_id" => id}

  defp task(ctx, workflow, attrs \\ %{}) do
    {:ok, task} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, Map.merge(%{title: "Work"}, attrs))

    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  defp blocking(task, daemon),
    do: Enum.find(Placement.explain(task), &(&1.daemon.id == daemon.id)).blocking_steps

  defp problems(task, daemon), do: task |> blocking(daemon) |> Enum.map(& &1.problem)

  defp dispatch(ctx) do
    ExecutionDispatcher.create_and_dispatch(
      Repo.Tasks.preload_for_rendering(Repo.reload!(ctx.task)),
      Repo.preload(ctx.step, :workflow),
      Repo.reload!(ctx.run)
    )
  end

  defp with_root_affinity(fun) do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    Application.put_env(:sacrum, :distributed_tickets, false)

    try do
      fun.()
    after
      Application.put_env(:sacrum, :distributed_tickets, previous)
    end
  end

  defp diagnosis(ctx) do
    query = """
    { activeRun(taskId: "#{ctx.task.id}") { admissionDiagnosis {
      code category automaticRetry blockingSteps { stepId harness provider problem }
    } } }
    """

    graphql(ctx, query)[:data]["activeRun"]["admissionDiagnosis"]
  end

  defp graphql(ctx, query) do
    {:ok, result} =
      Absinthe.run(query, SacrumWeb.Graphql.Schema, context: %{current_user: ctx.user})

    result
  end
end
