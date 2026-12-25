defmodule Sacrum.Orchestrator.StrictResumeTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{ExecutionDispatcher, SessionBinding}
  alias Sacrum.Repo.Schemas.StepExecution

  setup do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    step =
      create_step(user, workflow, %{name: "Review", step_order: 1, harness: "codex"})
      |> Repo.preload(:workflow)

    task =
      create_task(user, project, workflow)
      |> Sacrum.TestWorkspace.assign_workspace(user.id)
      |> Repo.Tasks.preload_for_rendering()

    subscribe_to_dispatch(task)

    %{
      user: user,
      task: task,
      project: project,
      step: step,
      source: %{"mode" => "resume", "step_id" => step.id}
    }
  end

  test "Review continues a failed run's conversation on the wire and in storage", ctx do
    prior = create_task_run(ctx.user, ctx.task, %{status: :queued})
    {:ok, review} = dispatch(ctx, prior, %{"mode" => "new"})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "run_step",
      payload: %{session: %{mode: "new"}}
    }

    {:ok, _} =
      Accounts.StepExecutions.update(review, %{status: "completed", native_session_id: "saved"})

    {:ok, _} = Accounts.TaskRuns.update(prior, %{status: :failed})
    run = create_task_run(ctx.user, ctx.task, %{status: :queued})
    {:ok, next} = dispatch(ctx, run, ctx.source)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "run_step",
      payload: %{session: %{mode: "resume", resume_id: "saved"}}
    }

    saved = Repo.get!(StepExecution, next.id)
    assert saved.task_run_id == run.id
    assert saved.conversation_root_execution_id == review.id
    assert saved.resume_session_id == "saved"

    assert {:ok, %{resume_session_id: nil, conversation_root_execution_id: "new"}} =
             SessionBinding.resolve(run, ctx.step, %{"mode" => "new"}, "new")
  end

  test "stop bypass cannot resume a saved turn from a run that missed the boundary", ctx do
    alias Sacrum.Orchestrator.{EntrySession, FSMData}
    alias Sacrum.Routing.SessionDirective

    prior = create_task_run(ctx.user, ctx.task, %{status: :failed})
    visit(prior, ctx.step, "saved")
    run = create_task_run(ctx.user, ctx.task, %{status: :queued})
    assert {:ok, %{resume_session_id: "saved"}} = resolve(ctx, run)

    source = ctx.step.id
    stop = Ecto.UUID.generate()
    loop = Ecto.UUID.generate()
    directive = %SessionDirective{mode: :resume, step_id: source}

    data = %FSMData{
      user_id: ctx.user.id,
      project_id: ctx.project.id,
      task: ctx.task,
      task_run_id: run.id,
      transition_sessions: %{{stop, loop} => directive}
    }

    assert {:error, {:session_not_found, ^source}} = EntrySession.stop_bypass(data, stop, loop)
  end

  test "current source blocks fallback even with missing root, native ID or incompatible harness",
       ctx do
    prior = create_task_run(ctx.user, ctx.task, %{status: :completed})
    visit(prior, ctx.step, "saved")
    run = create_task_run(ctx.user, ctx.task, %{status: :queued})
    current = visit(run, ctx.step, "current")
    assert {:ok, %{resume_session_id: "current"}} = resolve(ctx, run)
    Repo.update!(Ecto.Changeset.change(current, harness: "claude"))
    assert {:error, {:session_harness_mismatch, _}} = resolve(ctx, run)
    Repo.update!(Ecto.Changeset.change(current, native_session_id: nil))
    assert {:error, {:session_not_found, _}} = resolve(ctx, run)
    visit(run, ctx.step, "another")
    broken = visit(run, ctx.step, "broken")
    Repo.update!(Ecto.Changeset.change(broken, conversation_root_execution_id: nil))
    assert {:error, {:session_not_found, _}} = resolve(ctx, run)
  end

  test "ties use descending execution UUID and exclude other tickets and tenants", ctx do
    time = DateTime.utc_now()

    rows =
      for _ <- 1..2 do
        prior = create_task_run(ctx.user, ctx.task, %{status: :failed})
        visit(prior, ctx.step, prior.id, time)
      end

    winner = Enum.max_by(rows, & &1.id)
    other = create_task(ctx.user, ctx.project, ctx.step.workflow)
    visit(create_task_run(ctx.user, other, %{status: :completed}), ctx.step, "foreign")
    run = create_task_run(ctx.user, ctx.task, %{status: :queued})
    assert {:ok, result} = resolve(ctx, run)
    assert result.resume_session_id == winner.native_session_id
    assert result.conversation_root_execution_id == winner.id

    for field <- [:user_id, :project_id, :task_id] do
      assert {:error, {:session_not_found, _}} =
               resolve(ctx, Map.put(run, field, Ecto.UUID.generate()))
    end
  end

  defp visit(run, step, native, time \\ DateTime.utc_now()) do
    id = Ecto.UUID.generate()

    Repo.insert!(%StepExecution{
      id: id,
      user_id: run.user_id,
      project_id: run.project_id,
      task_id: run.task_id,
      task_run_id: run.id,
      step_id: step.id,
      step_name: step.name,
      harness: step.harness,
      config: step.config,
      status: "completed",
      native_session_id: native,
      conversation_root_execution_id: id,
      inserted_at: time
    })
  end

  defp resolve(ctx, run),
    do: SessionBinding.resolve(run, ctx.step, ctx.source, Ecto.UUID.generate())

  defp dispatch(ctx, run, directive),
    do: ExecutionDispatcher.create_and_dispatch(ctx.task, ctx.step, run, nil, session: directive)
end
