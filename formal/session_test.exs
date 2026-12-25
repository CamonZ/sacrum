defmodule Sacrum.SessionConformanceTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures

  alias Sacrum.Orchestrator.SessionBinding
  alias Sacrum.Repo.Schemas.{StepExecution, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.LlmInference
  alias Sacrum.Routing.SessionDirective

  @turn %{id: "turn", root: "root", native_session_id: "native", harness: "acp", provider: "a"}

  test "Lean and Elixir agree on all mode/observation pairs and two-role histories" do
    {output, status} =
      System.cmd("lean", ["-DwarningAsError=true", "--run", "formal/Session.lean"],
        stderr_to_stdout: true
      )

    assert status == 0, output
    lines = String.split(output, "\n", trim: true)
    expected = decisions() ++ histories() ++ strict_histories()
    assert lines == expected
  end

  defp decisions do
    step = %WorkflowStep{
      id: "destination",
      harness: "acp",
      config: %LlmInference{agent_config: %{"provider" => "a"}}
    }

    observations = [
      absent: {:absent, Map.take(@turn, [:harness, :provider])},
      missing: %{@turn | native_session_id: nil},
      unauthorized: :unauthorized,
      lookup_failed: :lookup_failed,
      harness: %{@turn | harness: "codex"},
      provider: %{@turn | provider: "b"},
      usable: @turn
    ]

    for mode <- [:omitted, :new, :resume, :resume_or_new, :fork], {name, obs} <- observations do
      directive =
        if mode != :omitted,
          do: %SessionDirective{mode: mode, step_id: if(mode != :new, do: "source")}

      result = SessionBinding.resolve_turn(step, directive, obs, "next")
      "Mode.#{mode} Observation.#{name} Decision.#{decision(result)}"
    end
  end

  defp decision({:error, _}), do: "error"

  defp decision(
         {:ok,
          %{
            resume_session_id: nil,
            conversation_root_execution_id: "next",
            forked_from_execution_id: nil
          }}
       ),
       do: "fresh"

  defp decision(
         {:ok,
          %{
            resume_session_id: "native",
            conversation_root_execution_id: "root",
            forked_from_execution_id: nil
          }}
       ),
       do: "resume"

  defp decision(
         {:ok,
          %{
            resume_session_id: "native",
            conversation_root_execution_id: "next",
            forked_from_execution_id: "turn"
          }}
       ),
       do: "fork"

  defp histories do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)
    roles = for i <- 0..1, do: create_step(user, workflow, %{step_order: i + 1, harness: "codex"})
    task = create_task(user, project, workflow)
    prior = create_task_run(user, task, %{status: :completed})
    visit(prior, hd(roles), true)

    for a <- [false, true], b <- [false, true] do
      run = create_task_run(user, task, %{status: :queued})
      visit(run, hd(roles), false)
      roots = Enum.zip_with(roles, [a, b], &visit(run, &1, &2))

      for dest <- 0..1, source <- 0..1 do
        step = Enum.at(roles, source)
        directive = %SessionDirective{mode: :resume_or_new, step_id: step.id}
        next = Ecto.UUID.generate()
        {:ok, result} = SessionBinding.resolve(run, Enum.at(roles, dest), directive, next)

        d =
          if result.resume_session_id do
            assert result.resume_session_id == step.name
            assert result.conversation_root_execution_id == Enum.at(roots, source)
            "resume"
          else
            assert result.conversation_root_execution_id == next
            "fresh"
          end

        "history #{a} #{b} #{dest} #{source} Decision.#{d}"
      end
    end
    |> List.flatten()
  end

  defp visit(run, step, completed) do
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
      status: if(completed, do: "completed", else: "failed"),
      native_session_id: step.name,
      conversation_root_execution_id: id
    })

    id
  end

  defp strict_histories do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    step =
      create_step(user, workflow, %{
        harness: "acp",
        config: %{"agent_config" => %{"provider" => "a"}}
      })

    directive = %SessionDirective{mode: :resume, step_id: step.id}
    stranger = create_user()
    other = create_project(stranger)
    foreign_workflow = create_workflow(stranger, other)
    create_step(stranger, foreign_workflow, %{})

    foreign =
      create_task_run(stranger, create_task(stranger, other, foreign_workflow), %{
        status: :completed
      })

    for now <- 0..4, recent <- 1..4 do
      task = create_task(user, project, workflow)
      failed = create_task_run(user, task, %{status: :failed})
      ended = create_task_run(user, task, %{status: :completed})
      run = create_task_run(user, task, %{status: :queued})
      time = DateTime.utc_now()
      ids = Enum.sort(for _ <- 1..4, do: Ecto.UUID.generate())

      for {{scope, kind}, id} <-
            Enum.zip([{run, now}, {failed, 4}, {ended, recent}, {foreign, 4}], ids),
          kind != 0 do
        strict_visit(scope, step, id, time, kind)
      end

      selected =
        case SessionBinding.resolve(run, step, directive, Ecto.UUID.generate()) do
          {:error, _} ->
            0

          {:ok, result} ->
            assert result.resume_session_id == result.conversation_root_execution_id
            Enum.find_index(ids, &(&1 == result.resume_session_id)) + 1
        end

      "strict #{now} #{recent} #{selected}"
    end
  end

  # 1 missing, 2 incompatible harness, 3 incompatible provider, 4 usable.
  defp strict_visit(run, step, id, time, kind) do
    Repo.insert!(%StepExecution{
      id: id,
      inserted_at: time,
      user_id: run.user_id,
      project_id: run.project_id,
      task_id: run.task_id,
      task_run_id: run.id,
      step_id: step.id,
      step_name: step.name,
      harness: if(kind == 2, do: "codex", else: "acp"),
      model_provider: if(kind == 3, do: "b", else: "a"),
      status: "completed",
      native_session_id: if(kind != 1, do: id),
      conversation_root_execution_id: id
    })
  end
end
