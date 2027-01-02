defmodule Sacrum.Repo.FailedDeliveryMigrationTest do
  @moduledoc "Marks failed deliveries recorded before the column existed, inside the sandbox transaction."
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.TaskRuns.Failure
  alias Sacrum.Repo.Schemas.StepExecution

  @version 20_270_102_040_000
  @undelivered "dispatch failed: :workspace_required"

  setup do
    user = create_user()
    project = create_project(user)
    {workflow, [step | _]} = linear_workflow_fixture(user, project, [%{"name" => "Work"}])
    %{user: user, project: project, workflow: workflow, step: step}
  end

  test "marks exactly the executions that ended their run undelivered", ctx do
    undelivered = ended(ctx, "failed", @undelivered, {:dispatch_failed, :workspace_required})

    accepted = [
      # The daemon failed it, then preparing the retry failed the run.
      ended(ctx, "failed", "tests failed", {:dispatch_failed, :config_render_failed}),
      # Its output alone proves nothing.
      ended(ctx, "failed", @undelivered, :retry_exhausted),
      ended(ctx, "completed", @undelivered, {:dispatch_failed, :workspace_required}),
      superseded(ctx)
    ]

    migrate(:down)
    migrate(:up)

    marked = Repo.all(from e in StepExecution, where: e.delivery_failed, select: e.id)
    assert marked == [undelivered.id]
    for execution <- accepted, do: assert(Repo.reload!(execution) == execution)
    assert Repo.reload!(undelivered) == %{undelivered | delivery_failed: true}
  end

  test "only a failed execution can be a failed delivery", ctx do
    execution = ended(ctx, "completed", "done", :retry_exhausted)

    assert_raise Ecto.ConstraintError, ~r/failed_delivery_is_failed/, fn ->
      Repo.update!(Ecto.Changeset.change(execution, delivery_failed: true))
    end
  end

  defp ended(ctx, status, output, reason) do
    {run, execution} = attempt(ctx, status, output)
    {:ok, _} = Failure.mark_if_active(run, reason)
    execution
  end

  # An earlier attempt of a run whose later delivery failed.
  defp superseded(ctx) do
    {run, execution} = attempt(ctx, "failed", @undelivered)
    task = Repo.get!(Sacrum.Repo.Schemas.Task, run.task_id)

    latest =
      create_step_execution(ctx.user, task, ctx.workflow, ctx.step, %{"task_run_id" => run.id})

    run = Repo.update!(Ecto.Changeset.change(run, latest_step_execution_id: latest.id))
    {:ok, _} = Failure.mark_if_active(run, {:dispatch_failed, :workspace_required})
    execution
  end

  defp attempt(ctx, status, output) do
    task = create_task(ctx.user, ctx.project, ctx.workflow)

    {:ok, run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, %{status: :executing})

    execution =
      create_step_execution(ctx.user, task, ctx.workflow, ctx.step, %{
        "task_run_id" => run.id,
        "status" => status,
        "output" => output
      })

    run = Repo.update!(Ecto.Changeset.change(run, latest_step_execution_id: execution.id))
    {run, Repo.reload!(execution)}
  end

  # The sandbox has one shared connection, so the migrator's own lock must be off.
  defp migrate(direction) do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    path =
      Application.app_dir(
        :sacrum,
        "priv/repo/migrations/20270102040000_mark_failed_deliveries.exs"
      )

    try do
      Code.require_file(path)

      assert [@version] =
               Ecto.Migrator.run(
                 Repo,
                 [{@version, Sacrum.Repo.Migrations.MarkFailedDeliveries}],
                 direction,
                 to: @version,
                 log: false,
                 migration_lock: false
               )
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end
end
