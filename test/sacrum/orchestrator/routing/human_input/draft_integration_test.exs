defmodule Sacrum.Orchestrator.Routing.HumanInput.DraftIntegrationTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures
  import Sacrum.HumanInputFixtures

  alias Sacrum.Orchestrator.Routing.HumanInput
  alias Sacrum.Orchestrator.Routing.HumanInput.Draft
  alias Sacrum.QueryCounter
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.HumanInput, as: HumanInputConfig

  describe "human_input resolution drafts" do
    @draft_schema %{
      "type" => "object",
      "properties" => %{
        "approved" => %{"type" => "boolean"},
        "reason" => %{"type" => "string"},
        "labels" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ["a", "b"]}}
      },
      "required" => ["approved", "reason"]
    }

    defp park_draft_gate(opts \\ []) do
      schema = Keyword.get(opts, :schema, @draft_schema)

      context =
        setup_human_input_workflow(
          next_final?: true,
          human_config: %{"artifact" => "resolution", "output_schema" => schema}
        )

      Map.put(context, :execution, park_at_gate(context))
    end

    test "submit resolves the gate with the draft as the artifact body" do
      %{user: user, task: task, execution: execution} = park_draft_gate()
      values = %{"approved" => true, "reason" => "fine", "labels" => ["a"]}
      assert {:ok, %{updated_at: %DateTime{}}} = Draft.set(user.id, execution.id, values)

      assert {{:ok, %{complete: true}}, statements} =
               assert_single_transaction_and_validation(fn ->
                 QueryCounter.capture(fn -> Draft.submit(user.id, execution.id) end)
               end)

      assert [run_lock, execution_lock] =
               Enum.filter(statements, &String.contains?(&1, "FOR UPDATE"))

      assert run_lock =~ ~r/FROM "task_runs"/
      assert execution_lock =~ ~r/FROM "step_executions"/

      wait_for_registry_clear(task.id)
      gate = Repo.get!(StepExecution, execution.id)
      assert gate.status == "completed"
      assert Jason.decode!(gate.output) == values

      artifact = Repo.one!(Sacrum.Repo.Schemas.Artifact)
      assert artifact.filename == "resolution.json"
      assert Jason.decode!(artifact.body) == values
    end

    test "gate attachments reject empty and whitespace-only artifact bodies with a changeset" do
      %{user: user, project: project, task: task, execution: execution} = park_draft_gate()

      for body <- ["", "  \t\n"] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 attach_artifact(
                   user,
                   project,
                   "step_execution",
                   execution.id,
                   "resolution",
                   body
                 )

        assert errors_on(changeset).body == ["can't be blank"]
        assert_still_waiting(task, execution)
      end
    end

    test "set and submit fail once the gate is resolved" do
      %{user: user, project: project, task: task, execution: execution} = park_draft_gate()

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 execution.id,
                 "resolution",
                 ~s({"approved": true, "reason": "r"})
               )

      wait_for_registry_clear(task.id)

      assert {:error, :human_input_execution_not_waiting} =
               Draft.set(user.id, execution.id, %{"approved" => false})

      assert {:error, :human_input_execution_not_waiting} = Draft.submit(user.id, execution.id)
    end

    test "a gate with a nested property is not draftable but still resolves by attach" do
      nested = %{
        "type" => "object",
        "properties" => %{"detail" => %{"type" => "object"}},
        "required" => ["detail"]
      }

      %{user: user, project: project, task: task, execution: execution} =
        park_draft_gate(schema: nested)

      refute HumanInputConfig.draftable?(execution.config)

      assert {:error, :human_input_not_draftable} =
               Draft.set(user.id, execution.id, %{"detail" => %{}})

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 execution.id,
                 "resolution",
                 ~s({"detail": {}})
               )

      wait_for_registry_clear(task.id)
    end

    test "only draftable gate entries read a previous execution's output for seeding" do
      nested = %{"type" => "object", "properties" => %{"detail" => %{"type" => "object"}}}

      for {schema, expected_reads} <- [{nested, 0}, {@draft_schema, 1}] do
        %{user: user, task: task, human_step: step} =
          setup_human_input_workflow(
            human_config: %{"artifact" => "resolution", "output_schema" => schema}
          )

        run = create_task_run(user, task)

        data = %Sacrum.Orchestrator.FSMData{
          user_id: user.id,
          project_id: task.project_id,
          task: task,
          task_run_id: run.id
        }

        assert {{:parked, _, []}, statements} =
                 QueryCounter.capture(fn -> HumanInput.handle_entry(data, task, step) end)

        # The visit counter and prompt history also read step_executions during entry.
        # Only seeding selects the previous response itself.
        seed_reads =
          Enum.filter(
            statements,
            &Regex.match?(~r/^SELECT \w+\."output" FROM "step_executions"/, &1)
          )

        assert length(seed_reads) == expected_reads
      end
    end

    test "a loop-back seeds the draft from the previous attempt, keeping valid keys" do
      %{user: user, task: task} = setup_human_input_review_loop()
      pid = start_orchestrator(task, user)
      await_exit(pid)
      [first_gate] = executions_for_task(task.id)
      assert first_gate.draft == %{}

      assert {:ok, _} =
               HumanInput.resume(user.id, first_gate.id, %{
                 "decision" => "revise",
                 "notes" => "tighten the scope",
                 "extra" => 1
               })

      wait_for_registry_clear(task.id)

      assert [_first, _route, second_gate] = executions_for_task(task.id)

      assert second_gate.draft == %{"decision" => "revise", "notes" => "tighten the scope"}
      assert second_gate.draft_updated_at
    end
  end

  # SQL telemetry cannot see validations or nested Repo transactions that reuse a connection.
  defp assert_single_transaction_and_validation(fun) do
    session = :trace.session_create(:draft_submission, self(), [])
    calls = [{Repo, :transact, 2}, {Sacrum.Orchestrator.OutputValidator, :validate_output, 2}]

    try do
      :trace.process(session, self(), true, [:call])
      for call <- calls, do: :trace.function(session, call, true, [:call_time])
      result = fun.()

      for call <- calls do
        assert match?({:call_time, [{_pid, 1, _, _}]}, :trace.info(session, call, :call_time)),
               "expected exactly one call to #{inspect(call)} during submission"
      end

      result
    after
      :trace.session_destroy(session)
    end
  end
end
