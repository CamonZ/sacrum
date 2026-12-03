defmodule Sacrum.Orchestrator.Routing.DeterministicRouteAtomicityTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures,
    only: [
      create_transition: 4,
      create_workflow: 3,
      create_user: 0,
      create_project: 1,
      create_task_run: 2
    ]

  import Ecto.Query

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.ExecutionDispatcher
  alias Sacrum.Orchestrator.Routing.{RouteRecovery, RouteStep}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun}
  alias Sacrum.Routing.RouteConfig

  describe "handle_deterministic_route_step/3" do
    test "routes structured inference from the TaskRun cursor and escalates uncertain output" do
      for {choice, probability, expected} <- [
            {"yes", 0.9, :accept},
            {"no", 0.9, :reject},
            {"yes", 0.6, :human}
          ] do
        fixture = structured_route_fixture(choice, probability)

        assert {{:next_state, :awaiting_execution}, _data, []} =
                 RouteStep.handle_deterministic_route_step(
                   fixture.data,
                   fixture.route,
                   fixture.program
                 )

        assert Repo.get!(Task, fixture.task.id).current_step_id ==
                 fixture.destinations[expected].id

        audit = deterministic_audit(fixture.task.id, fixture.route.id)
        assert audit.context["route"]["source_execution_id"] == fixture.source_execution.id
        assert audit.context["route"]["used_default"] == (expected == :human)

        audited = audit.context["route"]["context"]["previous_output"]
        assert audited["approved"]["choice"] == choice
        assert audited["approved"]["probabilities"][choice] == probability
        refute Map.has_key?(audited["approved"], "confidence")
        refute Map.has_key?(audited, "done")
      end
    end

    test "routes an explanation on its verdict and hands the explanation back to the implementer" do
      for {verdict, expected, expected_handoff} <- [
            {"needs_changes", :implementer, %{"how" => "Add the missing tests", "notes" => nil}},
            {"ready", :done, nil}
          ] do
        fixture = explain_route_fixture(verdict, "Add the missing tests")

        assert {{:next_state, :awaiting_execution}, returned_data, []} =
                 RouteStep.handle_deterministic_route_step(
                   fixture.data,
                   fixture.route,
                   fixture.program
                 )

        assert Repo.get!(Task, fixture.task.id).current_step_id ==
                 fixture.destinations[expected].id

        assert returned_data.pending_handoff == expected_handoff

        audit = deterministic_audit(fixture.task.id, fixture.route.id)
        assert audit.handoff == expected_handoff
        assert audit.context["route"]["used_default"] == false

        assert audit.context["route"]["context"]["previous_output"] == %{
                 "verdict" => verdict,
                 "explanation" => "Add the missing tests"
               }
      end
    end

    test "rejects stored answers that do not match the derived schema without committing a route" do
      for output <- [
            answers("yes", 1.5),
            Map.delete(answers("yes", 0.9), "done"),
            put_in(answers("yes", 0.9), ["approved", "choice"], "maybe")
          ] do
        fixture = structured_route_fixture("yes", 0.9)

        fixture.source_execution
        |> Ecto.Changeset.change(output: Jason.encode!(output))
        |> Repo.update!()

        assert {{:error, _}, _data, []} =
                 RouteStep.handle_deterministic_route_step(
                   fixture.data,
                   fixture.route,
                   fixture.program
                 )

        assert Repo.get!(Task, fixture.task.id).current_step_id == fixture.route.id

        assert Repo.get!(TaskRun, fixture.source_execution.task_run_id).latest_step_execution_id ==
                 fixture.source_execution.id

        assert Repo.aggregate(
                 from(e in StepExecution,
                   where: e.task_id == ^fixture.task.id and e.step_id == ^fixture.route.id
                 ),
                 :count
               ) == 0
      end
    end

    test "atomically persists a rendered handoff without transition metadata and dispatches it to the destination" do
      fixture = configured_intra_fixture()

      assert {{:next_state, :awaiting_execution}, returned_data, []} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert returned_data.pending_handoff == fixture.handoff

      assert %Task{current_step_id: destination_id} = Repo.get!(Task, fixture.task.id)
      assert destination_id == fixture.destination.id

      assert %StepExecution{
               id: audit_id,
               task_run_id: task_run_id,
               step_id: route_step_id,
               status: "completed",
               handoff: handoff,
               context: %{
                 "route" => %{
                   "mode" => "deterministic",
                   "source_execution_id" => source_execution_id,
                   "config_version" => 1,
                   "matched_rule_id" => "approved",
                   "used_default" => false,
                   "context" => %{
                     "execution" => %{"step_visit_count" => 1},
                     "previous_output" => %{
                       "route" => %{
                         "result" => "approved",
                         "handoff" => context_handoff
                       }
                     }
                   }
                 }
               },
               transition_result: transition_result
             } = deterministic_audit(fixture.task.id, fixture.route.id)

      assert route_step_id == fixture.route.id
      assert task_run_id == fixture.task_run.id
      assert source_execution_id == fixture.source_execution.id
      assert handoff == fixture.handoff
      assert context_handoff == fixture.source_handoff
      refute Map.has_key?(handoff, "type")
      refute Map.has_key?(handoff, "step_id")
      refute Map.has_key?(handoff, "workflow_id")

      assert Jason.decode!(transition_result) == %{
               "dest_id" => fixture.destination.id,
               "transition_type" => "intra_workflow"
             }

      assert %TaskRun{
               latest_step_execution_id: ^audit_id,
               status: :executing,
               outcome_kind: nil
             } = Repo.get!(TaskRun, fixture.task_run.id)

      assert Repo.get!(StepExecution, fixture.source_execution.id).transition_result == nil

      updated_task =
        Task
        |> Repo.get!(fixture.task.id)
        |> Sacrum.Repo.Tasks.preload_for_rendering()

      assert {:ok, destination_execution} =
               ExecutionDispatcher.create_and_dispatch(
                 updated_task,
                 fixture.destination,
                 fixture.task_run,
                 returned_data.pending_handoff
               )

      assert destination_execution.handoff == fixture.handoff
      assert Repo.get!(StepExecution, destination_execution.id).handoff == fixture.handoff
    end

    test "records the session directive and applies it with the handoff to the destination" do
      fixture =
        configured_intra_fixture(
          route_handoff_template(),
          &%{"mode" => "fork", "step_id" => &1.id}
        )

      {:ok, source_execution} =
        fixture.source_execution
        |> Ecto.Changeset.change(
          harness: fixture.destination.harness,
          native_session_id: "native-source",
          conversation_root_execution_id: fixture.source_execution.id
        )
        |> Repo.update()

      session = %{"mode" => "fork", "step_id" => source_execution.step_id}

      assert {{:next_state, :awaiting_execution}, returned_data, []} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert {:ok, returned_data.pending_session} ==
               Sacrum.Routing.SessionDirective.parse(session)

      assert %StepExecution{context: %{"route" => %{"session" => ^session}}} =
               deterministic_audit(fixture.task.id, fixture.route.id)

      updated_task =
        Task
        |> Repo.get!(fixture.task.id)
        |> Sacrum.Repo.Tasks.preload_for_rendering()

      assert {:ok, destination_execution} =
               ExecutionDispatcher.create_and_dispatch(
                 updated_task,
                 fixture.destination,
                 fixture.task_run,
                 returned_data.pending_handoff,
                 session: returned_data.pending_session
               )

      assert %{
               handoff: handoff,
               resume_session_id: "native-source",
               forked_from_execution_id: forked_from,
               conversation_root_execution_id: root
             } = Repo.get!(StepExecution, destination_execution.id)

      assert handoff == fixture.handoff
      assert forked_from == source_execution.id
      assert root == destination_execution.id

      # After a restart nothing is pending in memory; the retry still follows
      # the failed attempt.
      {:ok, _failed} =
        Accounts.StepExecutions.update(destination_execution, %{status: "failed"})

      restarted = %{
        returned_data
        | task: updated_task,
          pending_handoff: nil,
          pending_session: nil
      }

      assert {:ok, %{pending_handoff: nil, pending_session: nil}} =
               RouteRecovery.restore(restarted)

      assert {:ok, retry} =
               ExecutionDispatcher.create_and_dispatch(
                 updated_task,
                 fixture.destination,
                 fixture.task_run,
                 nil,
                 session: nil
               )

      assert %{
               handoff: ^handoff,
               resume_session_id: "native-source",
               forked_from_execution_id: ^forked_from,
               conversation_root_execution_id: retry_root
             } = Repo.get!(StepExecution, retry.id)

      assert retry_root == retry.id
    end

    test "a rule without a session directive records none and dispatches a new conversation" do
      fixture = configured_intra_fixture()

      assert {{:next_state, :awaiting_execution}, %{pending_session: nil}, []} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert %StepExecution{context: %{"route" => route}} =
               deterministic_audit(fixture.task.id, fixture.route.id)

      refute Map.has_key?(route, "session")
    end

    test "atomically persists an inter-workflow audit with the terminal TaskRun outcome" do
      fixture = configured_inter_fixture()

      assert {{:stop, :normal, %{outcome_kind: "completed"}}, returned_data,
              [{:notify_task_completed, task_id}]} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert task_id == fixture.task.id
      assert returned_data.pending_handoff == fixture.handoff

      assert %Task{
               workflow_id: workflow_id,
               current_step_id: current_step_id,
               status: "done",
               completed_at: completed_at
             } = Repo.get!(Task, fixture.task.id)

      assert workflow_id == fixture.destination_workflow.id
      assert current_step_id == fixture.destination.id
      assert completed_at

      assert %StepExecution{
               id: audit_id,
               workflow_id: source_workflow_id,
               handoff: handoff,
               context: %{
                 "route" => %{
                   "matched_rule_id" => "approved",
                   "source_execution_id" => source_execution_id,
                   "used_default" => false
                 }
               },
               transition_result: transition_result
             } = deterministic_audit(fixture.task.id, fixture.route.id)

      assert source_workflow_id == fixture.workflow.id
      assert source_execution_id == fixture.source_execution.id
      assert handoff == fixture.handoff

      assert Jason.decode!(transition_result) == %{
               "dest_id" => fixture.destination_workflow.id,
               "transition_type" => "inter_workflow"
             }

      assert %TaskRun{
               latest_step_execution_id: ^audit_id,
               status: :completed,
               outcome_kind: "completed",
               outcome_context: %{
                 "reason" => "finish_step",
                 "current_step_id" => destination_id
               }
             } = Repo.get!(TaskRun, fixture.task_run.id)

      assert destination_id == fixture.destination.id
      assert Repo.get!(StepExecution, fixture.source_execution.id).transition_result == nil
    end

    test "an inter_workflow decision resumes a conversation of the route's workflow in the same run" do
      fixture =
        configured_inter_fixture(
          destination_type: "llm_inference",
          session: &%{"mode" => "resume", "step_id" => &1.id}
        )

      {:ok, source_execution} =
        fixture.source_execution
        |> Ecto.Changeset.change(
          harness: fixture.destination.harness,
          native_session_id: "native-source",
          conversation_root_execution_id: fixture.source_execution.id
        )
        |> Repo.update()

      session = %{"mode" => "resume", "step_id" => source_execution.step_id}

      assert {{:next_state, :awaiting_execution}, returned_data, []} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert {:ok, returned_data.pending_session} ==
               Sacrum.Routing.SessionDirective.parse(session)

      assert %StepExecution{context: %{"route" => %{"session" => ^session}}} =
               deterministic_audit(fixture.task.id, fixture.route.id)

      updated_task =
        Task
        |> Repo.get!(fixture.task.id)
        |> Sacrum.Repo.Tasks.preload_for_rendering()

      assert updated_task.workflow_id == fixture.destination_workflow.id

      # A restart between the route commit and dispatch restores the directive.
      expected = returned_data.pending_session

      assert {:ok, %{pending_session: ^expected}} =
               RouteRecovery.restore(%{
                 returned_data
                 | task: updated_task,
                   pending_handoff: nil,
                   pending_session: nil
               })

      assert {:ok, destination_execution} =
               ExecutionDispatcher.create_and_dispatch(
                 updated_task,
                 fixture.destination,
                 fixture.task_run,
                 returned_data.pending_handoff,
                 session: session
               )

      assert %{
               resume_session_id: "native-source",
               forked_from_execution_id: nil,
               conversation_root_execution_id: root
             } = Repo.get!(StepExecution, destination_execution.id)

      assert root == source_execution.id
    end

    test "a stopped run fails before visit counting and destination graph loading" do
      fixture = configured_inter_fixture()
      Repo.update!(TaskRun.update_changeset(fixture.task_run, %{status: :stopped}))

      assert {{{:error, _}, _data, []}, [cursor_query]} =
               Sacrum.QueryCounter.capture(fn ->
                 RouteStep.handle_deterministic_route_step(
                   fixture.data,
                   fixture.route,
                   fixture.program
                 )
               end)

      assert cursor_query =~ ~s(FROM "task_runs")
      assert cursor_query =~ ~s(JOIN "step_executions")
    end

    test "a concurrent change after cursor loading is preserved on the returned TaskRun" do
      fixture = configured_intra_fixture()
      handler = {__MODULE__, make_ref()}
      marker = %{"writer" => "after provenance load"}

      # Insert a write at the SELECT boundary, before the route takes its run lock.
      :ok =
        :telemetry.attach(
          handler,
          [:sacrum, :repo, :query],
          fn _, _, %{query: query}, owner ->
            if self() == owner and query =~ ~s(FROM "task_runs") and
                 query =~ ~s(JOIN "step_executions") do
              :telemetry.detach(handler)
              Repo.update!(TaskRun.update_changeset(fixture.task_run, %{outcome_context: marker}))
            end
          end,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {{:next_state, :awaiting_execution}, data, []} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert data.task_run.outcome_context == marker
      assert Repo.reload!(data.task_run) == data.task_run
    end

    test "route loads topology only for a destination workflow and advances the run once" do
      for {fixture, loads, expected_state, run_status} <- [
            {configured_intra_fixture(), 0, :awaiting_execution, :executing},
            {configured_inter_fixture(), 1, :normal, :completed},
            {configured_inter_fixture(destination_type: "stop"), 1, :normal, :stopped}
          ] do
        {{decision, data, _effects}, statements} =
          Sacrum.QueryCounter.capture(fn ->
            RouteStep.handle_deterministic_route_step(
              fixture.data,
              fixture.route,
              fixture.program
            )
          end)

        assert elem(decision, 1) == expected_state
        persisted_run = Repo.get!(TaskRun, fixture.task_run.id)
        assert persisted_run.status == run_status
        assert data.task_run.latest_step_execution_id == persisted_run.latest_step_execution_id
        assert data.steps[fixture.destination.id].id == fixture.destination.id

        for table <- ["workflow_steps", "step_transitions"] do
          assert Enum.count(statements, &String.contains?(&1, ~s(FROM "#{table}"))) == loads
        end

        assert Enum.count(statements, fn sql ->
                 String.contains?(sql, ~s(FROM "task_runs")) and
                   String.contains?(sql, ~s(JOIN "step_executions"))
               end) == 1

        assert [run_lock, execution_lock] =
                 Enum.filter(statements, &String.contains?(&1, "FOR UPDATE"))

        assert run_lock =~ ~s(FROM "task_runs")
        assert execution_lock =~ ~s(FROM "step_executions")
        assert Enum.count(statements, &String.starts_with?(&1, ~s(UPDATE "task_runs"))) == 1
      end
    end

    test "a transition targeting a third workflow is rejected before route persistence" do
      fixture = configured_inter_fixture()
      user = %{id: fixture.data.user_id}
      project = %{id: fixture.data.project_id}
      third = create_workflow(user, project, %{name: "Unrelated workflow"})
      foreign_step = create_step(user, third, %{})

      # Simulate a stale or corrupt edge that bypassed authoring validation.
      from(t in Sacrum.Repo.Schemas.WorkflowTransition,
        where:
          t.from_workflow_id == ^fixture.workflow.id and
            t.to_workflow_id == ^fixture.destination_workflow.id
      )
      |> Repo.update_all(set: [target_step_id: foreign_step.id])

      assert {{:error, _}, _, []} =
               RouteStep.handle_deterministic_route_step(
                 fixture.data,
                 fixture.route,
                 fixture.program
               )

      assert_no_partial_route_commit(fixture)
    end

    test "finish and stop requests leave a stable cursor across duplicate route deliveries and restarts" do
      for initial_status <- [:executing, :stopping, :stopped] do
        fixture = configured_inter_fixture()

        if initial_status != :executing do
          fixture.task_run
          |> TaskRun.update_changeset(%{status: initial_status})
          |> Repo.update!()
        end

        Enum.reduce([:recover, :deliver, :recover, :deliver], initial_status, fn command,
                                                                                 status ->
          # Only the first delivery to an executing run can finish this visit.
          next_status =
            if {command, status} == {:deliver, :executing}, do: :completed, else: status

          task = Repo.get!(Task, fixture.task.id)

          case command do
            :deliver ->
              result =
                RouteStep.handle_deterministic_route_step(
                  fixture.data,
                  fixture.route,
                  fixture.program
                )

              assert elem(elem(result, 0), 0) == if(status == :executing, do: :stop, else: :error)

            :recover ->
              assert {:ok, recovered} = RouteRecovery.restore(%{fixture.data | task: task})
              assert recovered.pending_handoff == if(status == :completed, do: fixture.handoff)
          end

          run = Repo.get!(TaskRun, fixture.task_run.id)
          assert run.status == next_status

          audits =
            Repo.all(
              from e in StepExecution,
                where: e.task_id == ^task.id and e.step_id == ^fixture.route.id
            )

          if next_status == :completed do
            assert [audit] = audits
            assert run.latest_step_execution_id == audit.id
            assert Repo.get!(Task, task.id).current_step_id == fixture.destination.id
          else
            assert audits == []
            assert run.latest_step_execution_id == fixture.source_execution.id
            assert Repo.get!(Task, task.id).current_step_id == fixture.route.id
          end

          next_status
        end)
      end
    end

    test "rolls back every persistence stage without exposing a partial route decision" do
      Enum.each([:audit, :cursor, :task], fn stage ->
        fixture = configured_intra_fixture()
        trigger = install_failure_trigger(stage)

        try do
          assert_raise Postgrex.Error, fn ->
            RouteStep.handle_deterministic_route_step(
              fixture.data,
              fixture.route,
              fixture.program
            )
          end

          assert_no_partial_route_commit(fixture)
        after
          remove_failure_trigger(trigger)
        end

        assert {{:next_state, :awaiting_execution}, routed, []} =
                 RouteStep.handle_deterministic_route_step(
                   fixture.data,
                   fixture.route,
                   fixture.program
                 )

        audit = deterministic_audit(fixture.task.id, fixture.route.id)
        assert Repo.get!(TaskRun, fixture.task_run.id).latest_step_execution_id == audit.id
        assert routed.task.current_step_id == fixture.destination.id
        assert {:ok, recovered} = RouteRecovery.restore(%{routed | pending_handoff: nil})
        assert recovered.pending_handoff == fixture.handoff
      end)

      fixture = configured_inter_fixture()
      trigger = install_failure_trigger(:completion)

      try do
        assert_raise Postgrex.Error, fn ->
          RouteStep.handle_deterministic_route_step(fixture.data, fixture.route, fixture.program)
        end

        assert_no_partial_route_commit(fixture)
      after
        remove_failure_trigger(trigger)
      end
    end

    test "omitted and empty handoff templates do not persist or dispatch a handoff" do
      Enum.each([nil, %{}], fn handoff_template ->
        fixture = configured_intra_fixture(handoff_template)

        assert {{:next_state, :awaiting_execution}, returned_data, []} =
                 RouteStep.handle_deterministic_route_step(
                   fixture.data,
                   fixture.route,
                   fixture.program
                 )

        assert returned_data.pending_handoff == nil
        assert deterministic_audit(fixture.task.id, fixture.route.id).handoff == nil

        updated_task =
          Task
          |> Repo.get!(fixture.task.id)
          |> Sacrum.Repo.Tasks.preload_for_rendering()

        assert {:ok, destination_execution} =
                 ExecutionDispatcher.create_and_dispatch(
                   updated_task,
                   fixture.destination,
                   fixture.task_run,
                   returned_data.pending_handoff
                 )

        assert destination_execution.handoff == nil
        assert Repo.get!(StepExecution, destination_execution.id).handoff == nil
      end)
    end

    test "rejects saving a template that reads an undeclared predecessor value" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project, %{name: "Undeclared handoff workflow"})

      source =
        create_step(user, workflow, %{
          "name" => "source",
          "step_order" => 1,
          "config" => %{"output_schema" => predecessor_schema(["review"])}
        })

      destination = create_step(user, workflow, %{"name" => "review", "step_order" => 3})

      route =
        create_step(user, workflow, %{
          "name" => "route",
          "step_order" => 2,
          "step_type" => "route",
          "config" => %{
            "route_config" =>
              route_config(
                %{"type" => "intra_workflow", "step_id" => destination.id},
                %{"review" => "{{ previous_output.route.handoff.missing }}"}
              )
          }
        })

      create_transition(user, route, destination, nil)

      assert {:error, changeset} =
               Accounts.StepTransitions.insert(user.id, %{
                 "from_step_id" => source.id,
                 "to_step_id" => route.id,
                 "project_id" => source.project_id
               })

      assert [message] = errors_on(changeset).route_config
      assert message =~ "$.rules[0].handoff.review"
      assert message =~ ~s("missing" is not declared)
    end
  end

  defp configured_intra_fixture(handoff_template \\ route_handoff_template(), session \\ nil) do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project, %{name: "Intra route workflow"})

    source =
      create_step(user, workflow, %{
        "name" => "source",
        "step_order" => 1,
        "config" => %{"output_schema" => predecessor_schema(["review"])}
      })

    destination = create_step(user, workflow, %{"name" => "review", "step_order" => 3})

    route =
      create_step(user, workflow, %{
        "name" => "route",
        "step_order" => 2,
        "step_type" => "route",
        "config" => %{
          "route_config" =>
            route_config(
              %{"type" => "intra_workflow", "step_id" => destination.id},
              handoff_template,
              session && session.(source)
            )
        }
      })

    create_transition(user, route, destination, nil)
    create_transition(user, source, route, nil)

    {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})
    task = create_task(user, project, workflow)
    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: route.id))
    task_run = create_task_run(user, task)
    source_handoff = %{"review" => "needed"}
    handoff = rendered_handoff(source_handoff)

    source_execution =
      create_source_execution(user, task, workflow, source, task_run, source_handoff)

    task_run = update_cursor(task_run, source_execution.id)

    {:ok, program} = RouteConfig.decode(route.config.route_config)

    %{
      data: fsm_data(user, project, task, task_run, workflow, source, route, destination),
      destination: destination,
      handoff: handoff,
      program: program,
      route: route,
      source_execution: source_execution,
      source_handoff: source_handoff,
      task: task,
      task_run: task_run,
      workflow: workflow
    }
  end

  defp structured_route_fixture(choice, probability) do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project, %{name: "Structured route workflow"})

    source =
      create_step(user, workflow, %{
        "name" => "judge",
        "step_order" => 1,
        "step_type" => "structured_inference",
        "config" => %{
          "provider" => "typesafe",
          "model" => "jev",
          "state" => "task",
          "questions" => %{
            "approved" => %{
              "type" => "choice",
              "instructions" => "Are the requirements met?",
              "criteria" => %{"yes" => nil, "no" => nil}
            },
            "done" => %{"type" => "noul", "instructions" => "Is the work finished?"}
          }
        }
      })

    accept = create_step(user, workflow, %{"name" => "accept", "step_order" => 3})
    reject = create_step(user, workflow, %{"name" => "reject", "step_order" => 4})

    human =
      create_step(user, workflow, %{
        "name" => "human",
        "step_order" => 5,
        "step_type" => "human_input"
      })

    target = fn step -> %{"type" => "intra_workflow", "step_id" => step.id} end

    config = %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => "accept",
          "when" => %{
            "all" => [
              %{"ref" => "previous_output.approved.choice", "op" => "eq", "value" => "yes"},
              %{
                "ref" => "previous_output.approved.probabilities.yes",
                "op" => "gte",
                "value" => 0.8
              }
            ]
          },
          "transition" => target.(accept)
        },
        %{
          "id" => "reject",
          "when" => %{
            "all" => [
              %{"ref" => "previous_output.approved.choice", "op" => "eq", "value" => "no"},
              %{
                "ref" => "previous_output.approved.probabilities.no",
                "op" => "gte",
                "value" => 0.8
              }
            ]
          },
          "transition" => target.(reject)
        }
      ],
      "default" => %{"transition" => target.(human)}
    }

    route =
      create_step(user, workflow, %{
        "name" => "route",
        "step_order" => 2,
        "step_type" => "route",
        "config" => %{"route_config" => config}
      })

    create_transition(user, source, route, nil)
    create_transition(user, route, accept, nil)
    create_transition(user, route, reject, nil)
    create_transition(user, route, human, nil)
    {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})

    task = create_task(user, project, workflow)
    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: route.id))
    task_run = create_task_run(user, task)

    {:ok, source_execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        project_id: project.id,
        workflow_id: workflow.id,
        task_run_id: task_run.id,
        step_id: source.id,
        step_name: source.name,
        step_type: :structured_inference,
        status: "completed",
        output: Jason.encode!(answers(choice, probability))
      })

    task_run = update_cursor(task_run, source_execution.id)
    {:ok, program} = RouteConfig.decode(config)

    data = fsm_data(user, project, task, task_run, workflow, source, route, human)

    data = %{
      data
      | steps: data.steps |> Map.put(accept.id, accept) |> Map.put(reject.id, reject),
        transitions: %{source.id => [route.id], route.id => [accept.id, reject.id, human.id]}
    }

    %{
      data: data,
      destinations: %{accept: accept, reject: reject, human: human},
      program: program,
      route: route,
      source_execution: source_execution,
      task: task
    }
  end

  defp explain_route_fixture(verdict, explanation) do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project, %{name: "Explain route workflow"})

    source =
      create_step(user, workflow, %{
        "name" => "explain",
        "step_order" => 1,
        "harness" => "claude",
        "config" => %{
          "output_schema" => %{
            "type" => "object",
            "properties" => %{
              "verdict" => %{"type" => "string", "enum" => ["needs_changes", "ready"]},
              "explanation" => %{"type" => "string"},
              "notes" => %{"type" => "string"}
            },
            "required" => ["verdict", "explanation"],
            "additionalProperties" => false
          }
        }
      })

    implementer = create_step(user, workflow, %{"name" => "implementer", "step_order" => 3})
    done = create_step(user, workflow, %{"name" => "done", "step_order" => 4})
    target = fn step -> %{"type" => "intra_workflow", "step_id" => step.id} end

    # No default: the verdict enum is closed and both values are covered.
    config = %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => "needs-changes",
          "when" => %{
            "ref" => "previous_output.verdict",
            "op" => "eq",
            "value" => "needs_changes"
          },
          "transition" => target.(implementer),
          "handoff" => %{
            "how" => "{{ previous_output.explanation }}",
            "notes" => "{{ previous_output.notes? }}"
          }
        },
        %{
          "id" => "ready",
          "when" => %{"ref" => "previous_output.verdict", "op" => "eq", "value" => "ready"},
          "transition" => target.(done)
        }
      ]
    }

    route =
      create_step(user, workflow, %{
        "name" => "route",
        "step_order" => 2,
        "step_type" => "route",
        "config" => %{"route_config" => config}
      })

    create_transition(user, route, implementer, nil)
    create_transition(user, route, done, nil)
    create_transition(user, source, route, nil)
    {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})

    task = create_task(user, project, workflow)
    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: route.id))
    task_run = create_task_run(user, task)

    {:ok, source_execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        project_id: project.id,
        workflow_id: workflow.id,
        task_run_id: task_run.id,
        step_id: source.id,
        step_name: source.name,
        step_type: :llm_inference,
        status: "completed",
        output: Jason.encode!(%{"verdict" => verdict, "explanation" => explanation})
      })

    task_run = update_cursor(task_run, source_execution.id)
    {:ok, program} = RouteConfig.decode(config)

    data = fsm_data(user, project, task, task_run, workflow, source, route, implementer)

    data = %{
      data
      | steps: Map.put(data.steps, done.id, done),
        transitions: %{source.id => [route.id], route.id => [implementer.id, done.id]}
    }

    %{
      data: data,
      destinations: %{implementer: implementer, done: done},
      program: program,
      route: route,
      task: task
    }
  end

  defp answers(choice, probability) do
    other = if choice == "yes", do: "no", else: "yes"

    %{
      "approved" => %{
        "type" => "choice",
        "choice" => choice,
        "probabilities" => %{choice => probability, other => 1 - probability},
        "confidence" => 0.7
      },
      "done" => %{"type" => "noul", "noul" => 0.4}
    }
  end

  # `destination` is a finish step unless `:destination_type` is given;
  # `:session` builds the rule's directive from the source step.
  defp configured_inter_fixture(opts \\ []) do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project, %{name: "Source route workflow"})
    destination_workflow = create_workflow(user, project, %{name: "Destination route workflow"})

    source =
      create_step(user, workflow, %{
        "name" => "source",
        "step_order" => 1,
        "config" => %{"output_schema" => predecessor_schema(["review"])}
      })

    destination =
      create_step(user, destination_workflow, %{
        "name" => "done",
        "step_type" => Keyword.get(opts, :destination_type, "finish")
      })

    if destination.step_type == :stop do
      continuation =
        create_step(user, destination_workflow, %{"name" => "continue", "step_order" => 2})

      create_transition(user, destination, continuation, nil)
    end

    create_workflow_transition(user, workflow, destination_workflow, destination)
    session = if session_for = opts[:session], do: session_for.(source)

    route =
      create_step(user, workflow, %{
        "name" => "route",
        "step_order" => 2,
        "step_type" => "route",
        "config" => %{
          "route_config" =>
            route_config(
              %{"type" => "inter_workflow", "workflow_id" => destination_workflow.id},
              route_handoff_template(),
              session
            )
        }
      })

    create_transition(user, source, route, nil)

    {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})
    task = create_task(user, project, workflow)
    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: route.id))
    task_run = create_task_run(user, task)
    source_handoff = %{"review" => "needed"}
    handoff = rendered_handoff(source_handoff)

    source_execution =
      create_source_execution(user, task, workflow, source, task_run, source_handoff)

    task_run = update_cursor(task_run, source_execution.id)

    {:ok, program} = RouteConfig.decode(route.config.route_config)

    %{
      data: fsm_data(user, project, task, task_run, workflow, source, route),
      destination: destination,
      destination_workflow: destination_workflow,
      handoff: handoff,
      program: program,
      route: route,
      source_execution: source_execution,
      source_handoff: source_handoff,
      task: task,
      task_run: task_run,
      workflow: workflow
    }
  end

  defp assert_no_partial_route_commit(fixture) do
    assert %Task{workflow_id: workflow_id, current_step_id: current_step_id} =
             Repo.get!(Task, fixture.task.id)

    assert workflow_id == fixture.workflow.id
    assert current_step_id == fixture.route.id

    assert %TaskRun{latest_step_execution_id: cursor_id, status: :executing} =
             Repo.get!(TaskRun, fixture.task_run.id)

    assert cursor_id == fixture.source_execution.id

    assert Repo.aggregate(
             from(e in StepExecution,
               where: e.task_id == ^fixture.task.id and e.step_id == ^fixture.route.id
             ),
             :count
           ) == 0
  end

  defp deterministic_audit(task_id, route_step_id) do
    Repo.one!(
      from(e in StepExecution,
        where: e.task_id == ^task_id and e.step_id == ^route_step_id and e.status == "completed"
      )
    )
  end

  defp install_failure_trigger(stage) do
    suffix = System.unique_integer([:positive])
    function = "fail_deterministic_route_#{stage}_#{suffix}"
    trigger = "fail_deterministic_route_#{stage}_trigger_#{suffix}"
    {table, event, condition} = failure_trigger_definition(stage)

    Repo.query!("""
    CREATE FUNCTION #{function}() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'forced deterministic route #{stage} failure';
    END;
    $$ LANGUAGE plpgsql;
    """)

    Repo.query!("""
    CREATE TRIGGER #{trigger}
    BEFORE #{event} ON #{table}
    FOR EACH ROW
    #{condition}
    EXECUTE FUNCTION #{function}();
    """)

    %{function: function, table: table, trigger: trigger}
  end

  defp remove_failure_trigger(%{function: function, table: table, trigger: trigger}) do
    Repo.query!("DROP TRIGGER #{trigger} ON #{table}")
    Repo.query!("DROP FUNCTION #{function}()")
  end

  defp failure_trigger_definition(:audit),
    do: {"step_executions", "INSERT", "WHEN (NEW.step_type = 'route')"}

  defp failure_trigger_definition(:cursor),
    do: {"task_runs", "UPDATE", "WHEN (NEW.status = 'executing')"}

  defp failure_trigger_definition(:task), do: {"tasks", "UPDATE", ""}

  defp failure_trigger_definition(:completion),
    do: {"task_runs", "UPDATE", "WHEN (NEW.status = 'completed')"}

  defp fsm_data(user, project, task, task_run, workflow, source, route, destination \\ nil) do
    steps =
      [source, route, destination]
      |> Enum.reject(&is_nil/1)
      |> Map.new(&{&1.id, &1})

    transitions =
      case destination do
        nil -> %{source.id => [route.id], route.id => []}
        destination -> %{source.id => [route.id], route.id => [destination.id]}
      end

    %{
      user_id: user.id,
      project_id: project.id,
      task: task,
      task_run_id: task_run.id,
      task_run: task_run,
      workflow: workflow,
      steps: steps,
      transitions: transitions,
      transition_sessions: %{},
      slot_id: nil,
      pending_handoff: nil,
      pending_session: nil
    }
  end

  defp create_source_execution(user, task, workflow, source, task_run, handoff) do
    {:ok, execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        project_id: task.project_id,
        workflow_id: workflow.id,
        task_run_id: task_run.id,
        step_id: source.id,
        step_name: source.name,
        step_type: :llm_inference,
        status: "completed",
        output: Jason.encode!(%{"route" => %{"result" => "approved", "handoff" => handoff}})
      })

    execution
  end

  defp update_cursor(task_run, execution_id) do
    {:ok, task_run} =
      task_run
      |> TaskRun.update_changeset(%{latest_step_execution_id: execution_id})
      |> Repo.update()

    task_run
  end

  defp route_config(transition, handoff_template, session \\ nil) do
    rule =
      maybe_put_session(
        maybe_put_handoff(
          %{
            "id" => "approved",
            "when" => %{
              "ref" => "previous_output.route.result",
              "op" => "eq",
              "value" => "approved"
            },
            "transition" => transition
          },
          handoff_template
        ),
        session
      )

    %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [rule],
      "default" => %{"transition" => transition}
    }
  end

  defp route_handoff_template do
    %{
      "review" => "{{ previous_output.route.handoff.review }}",
      "result" => "{{ previous_output.route.result }}",
      "visit" => "{{ execution.step_visit_count }}"
    }
  end

  defp rendered_handoff(source_handoff) do
    %{
      "review" => source_handoff["review"],
      "result" => "approved",
      "visit" => 1
    }
  end

  defp maybe_put_session(decision, nil), do: decision
  defp maybe_put_session(decision, session), do: Map.put(decision, "session", session)

  defp maybe_put_handoff(decision, nil), do: decision
  defp maybe_put_handoff(decision, handoff), do: Map.put(decision, "handoff", handoff)

  defp predecessor_schema(handoff_keys) do
    handoff_properties = Map.new(handoff_keys, &{&1, %{"type" => "string"}})

    %{
      "type" => "object",
      "properties" => %{
        "route" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["result", "handoff"],
          "properties" => %{
            "result" => %{"type" => "string", "enum" => ["approved"]},
            "handoff" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => handoff_keys,
              "properties" => handoff_properties
            }
          }
        }
      },
      "required" => ["route"],
      "additionalProperties" => false
    }
  end

  defp create_task(user, project, workflow) do
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Deterministic route task"})
    task = assign_workspace(task, user.id)
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  defp create_step(user, workflow, attrs) do
    user |> Sacrum.OrchestratorFixtures.create_step(workflow, attrs) |> Repo.preload(:workflow)
  end

  defp create_workflow_transition(user, source, destination, target_step) do
    {:ok, _transition} =
      Accounts.WorkflowTransitions.insert(user.id, %{
        "from_workflow_id" => source.id,
        "to_workflow_id" => destination.id,
        "project_id" => source.project_id,
        "target_step_id" => target_step.id
      })
  end
end
