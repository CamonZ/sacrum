defmodule SacrumWeb.Graphql.RunEvidenceTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures

  alias Ecto.Multi
  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{ExecutionDispatcher, FSMData, OutputArtifact}
  alias Sacrum.Orchestrator.Routing.RouteStep
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.RouteFixtures
  alias Sacrum.Routing.RouteConfig
  alias SacrumWeb.Graphql.Schema

  @original String.duplicate("a", 40)
  @moved String.duplicate("b", 40)
  @secret "sk-abcdefghijklmnopqrstuvwxyz"

  @evidence """
  redacted renderedConfig nativeSessionId sourceRevision
  stepExecution { id stepName stepType status attempt retryOfExecutionId }
  session { resumeSessionId conversationRootExecutionId forkedFromExecutionId }
  routing {
    mode configVersion matchedRuleId usedDefault sourceExecutionId
    destinationType destinationId context session handoff
  }
  artifacts { artifactId revision filename writtenAt }
  unavailable { field reason }
  """

  setup do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    build =
      create_step(user, workflow, %{
        "name" => "build",
        "config" => %{
          "prompt" => "Build {{ task.title }} with password=hunter2",
          "agent_config" => %{"model" => "original-model", "api_key" => @secret},
          "output_schema" => RouteFixtures.predecessor_schema(["review"])
        },
        "persistence_options" => %{"artifact" => %{"logical_name" => "result"}}
      })

    review = create_step(user, workflow, %{"name" => "review", "step_order" => 3})

    route =
      create_step(user, workflow, %{
        "name" => "decide",
        "step_order" => 2,
        "step_type" => "route",
        "config" => %{
          "route_config" =>
            RouteFixtures.route_config(
              %{"type" => "intra_workflow", "step_id" => review.id},
              RouteFixtures.route_handoff_template()
            )
        }
      })

    create_transition(user, build, route)
    create_transition(user, route, review)
    {:ok, workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: build.id})

    location = enroll_location(user, project)
    report(location, 1, @original)

    task = create_task(user, project, workflow)

    {:ok, task} =
      Accounts.Tasks.update(task, %{
        workspace: %{daemon_id: location.daemon.id, worktree_path: "/tmp/evidence"}
      })

    %{
      user: user,
      other: create_user(),
      project: project,
      workflow: workflow,
      task: task,
      run: create_task_run(user, task),
      location: location,
      steps: %{build: build, route: route, review: review}
    }
  end

  test "evidence stays original after the workflow, checkout and artifact change", ctx do
    {failed, retry, artifact} = run_until_review(ctx)

    # The observer reads one page and then disconnects.
    {[newest], cursor} = page(ctx, nil)
    before = Map.new([failed, retry], &{&1.id, evidence(ctx, &1.id)})

    report(ctx.location, 2, @moved)
    {:ok, _} = Accounts.WorkflowSteps.update(ctx.steps.build, %{config: %{prompt: "Changed"}})
    {:ok, _} = Accounts.Artifacts.update(ctx.user.id, artifact.id, %{body: ~s({"later":true})})
    repeated = repeat_build(ctx)

    assert [newest | rest(ctx, cursor)] == Enum.drop(rest(ctx, nil), 1)
    assert Map.new([failed, retry], &{&1.id, evidence(ctx, &1.id)}) == before

    [route_row] = Enum.filter(rest(ctx, nil), &(&1["stepName"] == "decide"))

    assert Enum.map(rest(ctx, nil), &{&1["stepName"], &1["attempt"], &1["retryOfExecutionId"]}) ==
             [
               {"build", 1, nil},
               {"review", 1, nil},
               {"decide", 1, nil},
               {"build", 2, failed.id},
               {"build", 1, nil}
             ]

    original = before[retry.id]

    assert original["renderedConfig"]["prompt"] ==
             "Build #{ctx.task.title} with password=[REDACTED]"

    assert original["renderedConfig"]["agent_config"]["model"] == "original-model"
    assert original["redacted"]
    assert original["sourceRevision"] == @original
    assert original["nativeSessionId"] == "native-2"
    assert original["session"]["conversationRootExecutionId"] == retry.id
    assert original["unavailable"] == [%{"field" => "ROUTING", "reason" => "NOT_APPLICABLE"}]

    assert [%{"artifactId" => artifact_id, "revision" => 1, "filename" => "result.json"}] =
             original["artifacts"]

    assert %{"body" => body, "producingExecutionId" => producer} =
             artifact_revision(ctx.user, artifact_id, 1)

    assert {Jason.decode!(body), producer} == {output("needed"), retry.id}

    assert before[failed.id]["unavailable"] == [
             %{"field" => "NATIVE_SESSION_ID", "reason" => "NOT_RECORDED"},
             %{"field" => "ROUTING", "reason" => "NOT_APPLICABLE"},
             %{"field" => "ARTIFACTS", "reason" => "NOT_RECORDED"}
           ]

    routed = evidence(ctx, route_row["id"])

    assert %{
             "mode" => "deterministic",
             "matchedRuleId" => "approved",
             "usedDefault" => false,
             "destinationType" => "INTRA_WORKFLOW",
             "handoff" => %{"review" => "needed"}
           } = routed["routing"]

    assert routed["routing"]["sourceExecutionId"] == retry.id
    assert routed["routing"]["destinationId"] == ctx.steps.review.id

    assert Enum.map(routed["unavailable"], & &1["field"]) ==
             ~w(SESSION NATIVE_SESSION_ID SOURCE_REVISION ARTIFACTS)

    latest = evidence(ctx, repeated.id)
    assert latest["renderedConfig"]["prompt"] == "Changed"
    assert latest["sourceRevision"] == @moved
    refute inspect([before, routed, latest]) =~ @secret
    refute inspect([before, routed, latest]) =~ "hunter2"
  end

  test "deleting the workflow keeps its executions and their evidence", ctx do
    {failed, retry, _artifact} = run_until_review(ctx)
    timeline = rest(ctx, nil)
    before = evidence(ctx, retry.id)

    replacement = create_workflow(ctx.user, ctx.project)
    create_step(ctx.user, replacement, %{})
    {:ok, _} = ctx.task |> Repo.reload!() |> Repo.TaskWorkflows.assign_workflow(replacement)
    assert {:ok, _} = Accounts.Workflows.delete(ctx.workflow)

    assert rest(ctx, nil) == timeline
    assert evidence(ctx, retry.id) == before
    assert evidence(ctx, retry.id)["stepExecution"]["retryOfExecutionId"] == failed.id
  end

  test "a stale or missing checkout report leaves the source revision unrecorded", ctx do
    {:ok, _} =
      Accounts.ProjectLocations.set(ctx.user.id, ctx.project.id, ctx.location.id, false)

    execution = dispatch(ctx, ctx.steps.build)

    assert %{"field" => "SOURCE_REVISION", "reason" => "NOT_RECORDED"} in evidence(
             ctx,
             execution.id
           )["unavailable"]
  end

  test "another account and mismatched runs cannot read evidence or versions", ctx do
    {_failed, retry, artifact} = run_until_review(ctx)
    other_run = create_task_run(ctx.user, ctx.task, %{status: :completed})

    for {user, run} <- [{ctx.other, ctx.run}, {ctx.user, other_run}] do
      assert %{data: %{"stepExecutionEvidence" => nil}, errors: [_]} =
               graphql(user, evidence_query(run, retry.id))
    end

    for {user, revision} <- [{ctx.other, 1}, {ctx.user, 2}, {ctx.user, 0}] do
      assert %{data: %{"artifactRevision" => nil}, errors: [_]} =
               graphql(user, revision_query(artifact.id, revision))
    end
  end

  # A failed build, its successful retry, a route decision and the review it chose.
  defp run_until_review(ctx) do
    failed = dispatch(ctx, ctx.steps.build)
    {:ok, failed} = Accounts.StepExecutions.update(failed, %{status: "failed"})
    retry = dispatch(ctx, ctx.steps.build)

    {:ok, retry} =
      Accounts.StepExecutions.update(retry, %{
        status: "completed",
        native_session_id: "native-2",
        output: Jason.encode!(output("needed"))
      })

    data = %FSMData{
      user_id: ctx.user.id,
      project_id: ctx.project.id,
      task: ctx.task,
      task_run_id: ctx.run.id,
      current_execution_id: retry.id
    }

    prepared = OutputArtifact.prepare_completed(data, ctx.steps.build)

    {:ok, %{output_artifact: artifact}} =
      Multi.new() |> OutputArtifact.append_upsert_multi(data, prepared) |> Repo.transaction()

    decide(ctx)

    {:ok, _} =
      ctx |> dispatch(ctx.steps.review) |> Accounts.StepExecutions.update(%{status: "completed"})

    {failed, retry, artifact}
  end

  defp decide(ctx) do
    %{build: build, route: route, review: review} = ctx.steps
    task = move_to(ctx.task, route)
    run = Repo.get!(TaskRun, ctx.run.id)

    data =
      RouteFixtures.fsm_data(ctx.user, ctx.project, task, run, ctx.workflow, build, route, review)

    {:ok, program} = RouteConfig.decode(route.config.route_config)

    assert {{:next_state, _}, _data, _effects} =
             RouteStep.handle_deterministic_route_step(data, route, program)
  end

  defp repeat_build(ctx) do
    dispatch(ctx, Repo.reload!(ctx.steps.build))
  end

  defp dispatch(ctx, step) do
    task = move_to(ctx.task, step)
    run = Repo.get!(TaskRun, ctx.run.id)
    assert {:ok, execution} = ExecutionDispatcher.create_and_dispatch(task, step, run)
    execution
  end

  defp move_to(task, step) do
    task |> Repo.reload!() |> Ecto.Changeset.change(current_step_id: step.id) |> Repo.update!()
  end

  defp output(review),
    do: %{"route" => %{"result" => "approved", "handoff" => %{"review" => review}}}

  defp enroll_location(user, project) do
    id = Ecto.UUID.generate()
    {:ok, daemon, token} = Accounts.Daemons.create(user.id)
    {:ok, daemon, _} = Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: id)
    :ok = Sacrum.TestWorkspace.connect_daemon(daemon.id, user.id)
    {:ok, membership} = Accounts.ProjectLocations.set(user.id, project.id, id, true)
    %{id: id, daemon: daemon, project_id: project.id, generation: membership.generation}
  end

  defp report(location, sequence, revision) do
    assert {:ok, _} =
             Accounts.ProjectLocations.report(location.daemon, %{
               "project_id" => location.project_id,
               "generation" => location.generation,
               "ready" => true,
               "sequence" => sequence,
               "revision" => revision
             })
  end

  defp rest(ctx, cursor) do
    case page(ctx, cursor) do
      {entries, nil} -> entries
      {entries, next} -> entries ++ rest(ctx, next)
    end
  end

  defp page(ctx, cursor) do
    before = if cursor, do: ~s(beforeCursor: "#{cursor}"), else: ""

    assert %{data: %{"taskRunExecutions" => page}} =
             graphql(ctx.user, """
             { taskRunExecutions(taskRunId: "#{ctx.run.id}", limit: 1 #{before}) {
               nextCursor entries { id stepName stepType status attempt retryOfExecutionId }
             } }
             """)

    {page["entries"], page["nextCursor"]}
  end

  defp evidence(ctx, execution_id) do
    assert %{data: %{"stepExecutionEvidence" => evidence}} =
             graphql(ctx.user, evidence_query(ctx.run, execution_id))

    absent = for {field, nil} <- evidence, do: field |> Macro.underscore() |> String.upcase()
    assert Enum.sort(absent) == evidence["unavailable"] |> Enum.map(& &1["field"]) |> Enum.sort()
    evidence
  end

  defp evidence_query(run, id) do
    ~s|{ stepExecutionEvidence(taskRunId: "#{run.id}", stepExecutionId: "#{id}") { #{@evidence} } }|
  end

  defp artifact_revision(user, id, revision) do
    assert %{data: %{"artifactRevision" => version}} = graphql(user, revision_query(id, revision))
    version
  end

  defp revision_query(id, revision) do
    ~s|{ artifactRevision(artifactId: "#{id}", revision: #{revision}) { revision body producingExecutionId } }|
  end

  defp graphql(user, query) do
    {:ok, result} = Absinthe.run(query, Schema, context: %{current_user: user})
    result
  end
end
