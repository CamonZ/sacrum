defmodule Sacrum.Repo.Schemas.WorkflowStepAcpContractTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts
  alias Sacrum.Accounts.SessionLogs.UsageRollups
  alias Sacrum.HarnessDaemonGen
  alias Sacrum.Orchestrator.{ExecutionDispatcher, SessionBinding}
  alias Sacrum.Repo.{Projects, Users, WorkflowBundles, Workflows, WorkflowSteps}
  alias Sacrum.Repo.Schemas.{DaemonReport, SessionLog, StepExecution, Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.LlmInference
  alias Sacrum.Routing.SessionDirective

  @strict_schema %{
    "type" => "object",
    "properties" => %{"ok" => %{"type" => "boolean"}},
    "required" => ["ok"],
    "additionalProperties" => false
  }

  @acp_unsupported_agent_config %{
    "reasoning_effort" => "high",
    "personality" => "pragmatic",
    "verbosity" => "high",
    "permission_mode" => "acceptEdits",
    "allowed_tools" => ["Read"],
    "disallowed_tools" => ["Bash"],
    "mcp_config" => ["/etc/mcp.json"],
    "strict_mcp_config" => true,
    "codex_model_provider" => "openai"
  }

  @structured_questions %{
    "ready" => %{
      "type" => "noul",
      "instructions" => "Is the change ready?"
    }
  }

  describe "WorkflowStep harness, step_type, and provider oracle" do
    property "create and update changesets match the harness and provider contract" do
      custom_provider = Ecto.UUID.generate()

      check all(
              harness <- member_of([nil, "codex", "claude", "typesafe", "acp", "invalid"]),
              step_type <-
                member_of([
                  "llm_inference",
                  "structured_inference",
                  "execute",
                  "route",
                  "wait_children",
                  "human_input",
                  "stop",
                  "finish"
                ]),
              provider <-
                member_of([
                  nil,
                  "openai",
                  "codex",
                  "anthropic",
                  "claude",
                  "typesafe",
                  "acp",
                  "gemini-neon",
                  custom_provider
                ]),
              operation <- member_of([:create, :update]),
              max_runs: 250
            ) do
        changeset = build_step_changeset(operation, step_type, harness, provider)
        expected_valid? = oracle_step_valid?(step_type, harness, provider)

        assert changeset.valid? == expected_valid?,
               "mismatch for operation=#{operation} step_type=#{step_type} harness=#{inspect(harness)} provider=#{inspect(provider)} errors=#{inspect(errors_on(changeset))}"

        cond do
          expected_valid? ->
            :ok

          step_type == "llm_inference" and harness == "acp" and is_nil(provider) ->
            assert "$.agent_config.provider: is required for acp harness" in errors_on(changeset).config.agent_config

          true ->
            assert Map.has_key?(errors_on(changeset), :harness)
        end
      end
    end

    property "acp llm_inference config oracle rejects output_schema and unsupported agent_config keys on create and update" do
      unsupported_keys = Map.keys(@acp_unsupported_agent_config)

      check all(
              provider <- member_of([nil, "acp", "gemini-neon", Ecto.UUID.generate()]),
              include_model? <- boolean(),
              include_speed_tier? <- boolean(),
              include_output_schema? <- boolean(),
              bad_keys <- uniq_list_of(member_of(unsupported_keys), max_length: 4),
              operation <- member_of([:create, :update]),
              max_runs: 200
            ) do
        allowed_config =
          %{}
          |> maybe_put("provider", provider)
          |> maybe_put("model", if(include_model?, do: "gemini-4-neon"))
          |> maybe_put("speed_tier", if(include_speed_tier?, do: "fast"))

        unsupported_config = Map.take(@acp_unsupported_agent_config, bad_keys)
        agent_config = Map.merge(allowed_config, unsupported_config)

        config =
          %{"prompt" => "Implement the task", "agent_config" => agent_config}
          |> maybe_put("output_schema", if(include_output_schema?, do: @strict_schema))

        changeset = build_acp_llm_changeset(operation, config)

        expected_valid? =
          not is_nil(provider) and not include_output_schema? and bad_keys == []

        assert changeset.valid? == expected_valid?,
               "mismatch for operation=#{operation} output_schema=#{include_output_schema?} bad_keys=#{inspect(bad_keys)} errors=#{inspect(errors_on(changeset))}"

        if include_output_schema? do
          assert "is not supported for acp harness" in get_in(errors_on(changeset), [
                   :config,
                   :output_schema
                 ])
        end

        if is_nil(provider) do
          assert "$.agent_config.provider: is required for acp harness" in errors_on(changeset).config.agent_config
        end

        for key <- bad_keys do
          assert "$.agent_config.#{key}: is not supported for acp harness" in get_in(
                   errors_on(changeset),
                   [:config, :agent_config]
                 )
        end
      end
    end

    test "acp llm_inference rejects artifact persistence with or without output_schema" do
      without_schema =
        WorkflowStep.create_changeset(%WorkflowStep{}, %{
          "name" => "ACP Step",
          "step_type" => "llm_inference",
          "harness" => "acp",
          "persistence_options" => %{"artifact" => %{"logical_name" => "report"}},
          "config" => %{"prompt" => "Write report", "agent_config" => %{"provider" => "vibe"}}
        })

      refute without_schema.valid?

      assert "artifact persistence requires output_schema" in errors_on(without_schema).persistence_options

      with_schema =
        WorkflowStep.create_changeset(%WorkflowStep{}, %{
          "name" => "ACP Step",
          "step_type" => "llm_inference",
          "harness" => "acp",
          "persistence_options" => %{"artifact" => %{"logical_name" => "report"}},
          "config" => %{"prompt" => "Write report", "output_schema" => @strict_schema}
        })

      refute with_schema.valid?
      assert "is not supported for acp harness" in errors_on(with_schema).config.output_schema
    end
  end

  describe "session routing oracle across directives, carriers, and dispatch" do
    property "SessionDirective.validate_source and validate_workflow_source match the harness and ACP provider oracle" do
      workflow_id = Ecto.UUID.generate()

      provider_gen =
        member_of([
          nil,
          "",
          "   ",
          "antigravity",
          " Antigravity ",
          "vibe",
          "gemini-neon"
        ])

      check all(
              source_harness <- member_of(["codex", "claude", "typesafe", "acp"]),
              dest_harness <- member_of(["codex", "claude", "typesafe", "acp"]),
              source_provider <- provider_gen,
              dest_provider <- provider_gen,
              mode <- member_of([:new, :resume, :fork]),
              explicit_source? <- boolean(),
              max_runs: 300
            ) do
        source_step = %WorkflowStep{
          id: Ecto.UUID.generate(),
          workflow_id: workflow_id,
          step_type: :llm_inference,
          harness: source_harness,
          config: %LlmInference{agent_config: maybe_put(%{}, "provider", source_provider)}
        }

        dest_step = %WorkflowStep{
          id: Ecto.UUID.generate(),
          workflow_id: workflow_id,
          step_type: :llm_inference,
          harness: dest_harness,
          config: %LlmInference{agent_config: maybe_put(%{}, "provider", dest_provider)}
        }

        steps = %{source_step.id => source_step, dest_step.id => dest_step}
        step_id = if mode != :new and explicit_source?, do: source_step.id
        directive = %{mode: mode, step_id: step_id}

        expected_source =
          oracle_validate_source(
            mode,
            step_id,
            source_harness,
            source_provider,
            dest_harness,
            dest_provider
          )

        result = SessionDirective.validate_source(directive, dest_step, "$.session", steps)

        assert result == expected_source,
               "source mismatch for mode=#{mode} explicit=#{explicit_source?} source={#{source_harness}, #{inspect(source_provider)}} dest={#{dest_harness}, #{inspect(dest_provider)}} got=#{inspect(result)} expected=#{inspect(expected_source)}"

        expected_workflow_ok? = mode == :new or not is_nil(step_id)

        wf_result =
          SessionDirective.validate_workflow_source(directive, workflow_id, "$.session", steps)

        assert wf_result == :ok == expected_workflow_ok?
      end
    end

    property "SessionBinding.resolve_turn enforces harness and ACP same-provider compatibility across provider sources" do
      provider_gen = member_of([nil, "", "  ", "antigravity", " Antigravity ", "vibe"])

      check all(
              step_harness <- member_of(["codex", "claude", "typesafe", "acp"]),
              turn_harness <- member_of([nil, "codex", "claude", "typesafe", "acp"]),
              step_provider <- provider_gen,
              turn_model_provider <- provider_gen,
              turn_config_provider <- provider_gen,
              mode <- member_of([:new, :resume, :fork]),
              max_runs: 300
            ) do
        step = %WorkflowStep{
          id: Ecto.UUID.generate(),
          step_type: :llm_inference,
          harness: step_harness,
          config: %LlmInference{agent_config: maybe_put(%{}, "provider", step_provider)}
        }

        source_id = Ecto.UUID.generate()
        execution_id = Ecto.UUID.generate()

        directive = %SessionDirective{
          mode: mode,
          step_id: if(mode == :new, do: nil, else: source_id)
        }

        turn =
          if turn_harness do
            %{
              id: Ecto.UUID.generate(),
              root: Ecto.UUID.generate(),
              native_session_id: "native-session-1",
              harness: turn_harness,
              model_provider: turn_model_provider,
              config: %LlmInference{
                agent_config: maybe_put(%{}, "provider", turn_config_provider)
              }
            }
          end

        actual = SessionBinding.resolve_turn(step, directive, turn, execution_id)

        expected =
          oracle_resolve_turn(
            mode,
            step_harness,
            step_provider,
            turn,
            source_id,
            execution_id
          )

        assert actual == expected,
               "resolve_turn mismatch for mode=#{mode} step={#{step_harness}, #{inspect(step_provider)}} turn=#{inspect(turn)} got=#{inspect(actual)} expected=#{inspect(expected)}"
      end
    end

    test "save-time carriers allow same-provider acp resume/fork and reject cross-provider acp" do
      {user, project} = create_user_and_project()
      {:ok, workflow} = Workflows.insert(project, %{name: "ACP Flow", user_id: user.id})
      {:ok, other_workflow} = Workflows.insert(project, %{name: "ACP Other", user_id: user.id})

      {:ok, acp_a} =
        WorkflowSteps.insert(workflow, %{
          name: "ACP Antigravity A",
          step_order: 1,
          step_type: :llm_inference,
          harness: "acp",
          config: %{"prompt" => "Step A", "agent_config" => %{"provider" => "antigravity"}}
        })

      {:ok, acp_b} =
        WorkflowSteps.insert(workflow, %{
          name: "ACP Antigravity B",
          step_order: 2,
          step_type: :llm_inference,
          harness: "acp",
          config: %{"prompt" => "Step B", "agent_config" => %{"provider" => " Antigravity "}}
        })

      {:ok, acp_vibe} =
        WorkflowSteps.insert(workflow, %{
          name: "ACP Vibe",
          step_order: 3,
          step_type: :llm_inference,
          harness: "acp",
          config: %{"prompt" => "Step Vibe", "agent_config" => %{"provider" => "vibe"}}
        })

      {:ok, stop_step} =
        WorkflowSteps.insert(workflow, %{
          name: "Pause",
          step_order: 5,
          step_type: :stop,
          harness: "acp"
        })

      {:ok, route_step} =
        WorkflowSteps.insert(workflow, %{
          name: "Router",
          step_order: 6,
          step_type: :route,
          harness: "acp"
        })

      {:ok, _other_entry} =
        WorkflowSteps.insert(other_workflow, %{
          name: "Other Entry",
          step_order: 1,
          step_type: :llm_inference,
          harness: "acp",
          config: %{"prompt" => "Other", "agent_config" => %{"provider" => "antigravity"}}
        })

      # Same-provider ACP step transitions (mode new, resume, fork) succeed.
      assert {:ok, _} =
               WorkflowSteps.sync_transitions(acp_a, [
                 %{to_step_id: acp_b.id, session: %{"mode" => "resume", "step_id" => acp_a.id}}
               ])

      assert {:ok, _} =
               WorkflowSteps.sync_transitions(stop_step, [
                 %{to_step_id: acp_b.id, session: %{"mode" => "fork", "step_id" => acp_a.id}}
               ])

      # Cross-provider ACP step transitions are rejected.
      assert {:error, cross_provider_cs} =
               WorkflowSteps.sync_transitions(acp_a, [
                 %{to_step_id: acp_vibe.id, session: %{"mode" => "resume", "step_id" => acp_a.id}}
               ])

      assert Enum.any?(
               errors_on(cross_provider_cs).session,
               &(&1 =~ "must use the same ACP provider as the destination step")
             )

      # Updating a step's ACP provider to mismatch an existing resume/fork edge is rejected.
      assert {:error, update_provider_cs} =
               WorkflowSteps.update(acp_b, %{
                 config: %{"prompt" => "Step B", "agent_config" => %{"provider" => "vibe"}}
               })

      assert Enum.any?(
               errors_on(update_provider_cs).session,
               &(&1 =~ "must use the same ACP provider as the destination step")
             )

      # wait_children accepts fork:<acp_step>.
      assert {:ok, wait_step} =
               WorkflowSteps.insert(workflow, %{
                 name: "Wait",
                 step_order: 7,
                 step_type: :wait_children,
                 harness: "acp",
                 config: %{"session" => %{"mode" => "fork", "step_id" => acp_a.id}}
               })

      assert wait_step.config.session == %{"mode" => "fork", "step_id" => acp_a.id}

      # Route rules accept intra-workflow same-provider ACP resume and inter-workflow ACP fork.
      valid_route_config = %{
        "version" => 1,
        "match_policy" => "exactly_one",
        "rules" => [
          %{
            "id" => "continue_same",
            "when" => %{"ref" => "task.level", "op" => "eq", "value" => "task"},
            "transition" => %{"type" => "intra_workflow", "step_id" => acp_b.id},
            "session" => %{"mode" => "resume", "step_id" => acp_a.id}
          },
          %{
            "id" => "handoff_inter",
            "when" => %{"ref" => "task.level", "op" => "eq", "value" => "ticket"},
            "transition" => %{
              "type" => "inter_workflow",
              "workflow_id" => other_workflow.id
            },
            "session" => %{"mode" => "fork", "step_id" => acp_a.id}
          }
        ]
      }

      assert {:ok, _} =
               WorkflowSteps.update(route_step, %{config: %{"route_config" => valid_route_config}})

      # Route rule rejects cross-provider ACP resume.
      bad_route_config = %{
        "version" => 1,
        "match_policy" => "exactly_one",
        "rules" => [
          %{
            "id" => "continue_cross",
            "when" => %{"ref" => "task.level", "op" => "eq", "value" => "task"},
            "transition" => %{"type" => "intra_workflow", "step_id" => acp_vibe.id},
            "session" => %{"mode" => "resume", "step_id" => acp_a.id}
          }
        ]
      }

      assert {:error, route_cs} =
               WorkflowSteps.update(route_step, %{config: %{"route_config" => bad_route_config}})

      assert Enum.any?(
               errors_on(route_cs).route_config,
               &(&1 =~ "must use the same ACP provider as the destination step")
             )
    end

    test "switching an existing codex step to acp is rejected as a harness mismatch when referenced by resume or fork" do
      {user, project} = create_user_and_project()
      {:ok, workflow} = Workflows.insert(project, %{name: "Switch Flow", user_id: user.id})

      {:ok, step_a} =
        WorkflowSteps.insert(workflow, %{
          name: "Step A",
          step_order: 1,
          step_type: :llm_inference,
          harness: "codex",
          config: %{"prompt" => "A"}
        })

      {:ok, step_b} =
        WorkflowSteps.insert(workflow, %{
          name: "Step B",
          step_order: 2,
          step_type: :llm_inference,
          harness: "codex",
          config: %{"prompt" => "B"}
        })

      {:ok, _} =
        WorkflowSteps.sync_transitions(step_a, [
          %{to_step_id: step_b.id, session: %{"mode" => "resume", "step_id" => step_a.id}}
        ])

      assert {:error, changeset} =
               WorkflowSteps.update(step_b, %{
                 harness: "acp",
                 config: %{"prompt" => "B", "agent_config" => %{"provider" => "vibe"}}
               })

      assert Enum.any?(
               errors_on(changeset).session,
               &(&1 =~ "must use the same harness as the destination step")
             )
    end
  end

  describe "end-to-end ACP bundle, dispatch, daemon report, session logs, and GraphQL metadata" do
    test "workflow bundles import acp steps with resume/fork directives and reject cross-provider acp bundles" do
      {user, project} = create_user_and_project()

      bundle = %{
        "workflows" => [
          %{
            "workflow_ref" => "acp_flow",
            "name" => "ACP Flow",
            "steps" => [
              %{
                "step_ref" => "implement",
                "name" => "Implement",
                "step_type" => "llm_inference",
                "step_order" => 1,
                "harness" => "acp",
                "config" => %{
                  "version" => 1,
                  "prompt" => "Solve {{ task.title }}",
                  "agent_config" => %{
                    "provider" => "gemini-neon",
                    "model" => "gemini-4-neon",
                    "speed_tier" => "fast"
                  }
                }
              },
              %{
                "step_ref" => "review",
                "name" => "Review",
                "step_type" => "llm_inference",
                "step_order" => 2,
                "harness" => "acp",
                "config" => %{
                  "version" => 1,
                  "prompt" => "Review {{ task.title }}",
                  "agent_config" => %{
                    "provider" => "gemini-neon"
                  }
                }
              },
              %{
                "step_ref" => "wait",
                "name" => "Wait Children",
                "step_type" => "wait_children",
                "step_order" => 3,
                "harness" => "acp",
                "config" => %{
                  "version" => 1,
                  "session" => %{"mode" => "fork", "step_ref" => "implement"}
                }
              },
              %{
                "step_ref" => "done",
                "name" => "Done",
                "step_type" => "finish",
                "step_order" => 4,
                "harness" => "acp"
              }
            ]
          }
        ],
        "step_edges" => [
          %{
            "from" => %{"workflow_ref" => "acp_flow", "step_ref" => "implement"},
            "to" => %{"workflow_ref" => "acp_flow", "step_ref" => "review"},
            "session" => %{"mode" => "resume", "step_ref" => "implement"}
          },
          %{
            "from" => %{"workflow_ref" => "acp_flow", "step_ref" => "review"},
            "to" => %{"workflow_ref" => "acp_flow", "step_ref" => "wait"}
          },
          %{
            "from" => %{"workflow_ref" => "acp_flow", "step_ref" => "wait"},
            "to" => %{"workflow_ref" => "acp_flow", "step_ref" => "done"}
          }
        ]
      }

      assert {:ok, imported} = Accounts.WorkflowBundles.import(user.id, project.id, bundle)
      step_id = get_in(imported.step_mappings, ["acp_flow", "implement"])
      review_id = get_in(imported.step_mappings, ["acp_flow", "review"])
      wait_id = get_in(imported.step_mappings, ["acp_flow", "wait"])

      step = Repo.get!(WorkflowStep, step_id)
      assert step.harness == "acp"
      assert step.config.agent_config["provider"] == "gemini-neon"
      assert step.config.agent_config["model"] == "gemini-4-neon"
      assert step.config.agent_config["speed_tier"] == "fast"

      wait_step = Repo.get!(WorkflowStep, wait_id)
      assert wait_step.config.session == %{"mode" => "fork", "step_id" => step_id}

      transition =
        Repo.get_by!(Sacrum.Repo.Schemas.StepTransition,
          from_step_id: step_id,
          to_step_id: review_id
        )

      assert transition.session == %{"mode" => "resume", "step_id" => step_id}

      # Rejects unsupported agent_config key in ACP bundle.
      invalid_bundle =
        put_in(bundle, ["workflows", Access.at(0), "name"], "ACP Flow Invalid")
        |> put_in(
          [
            "workflows",
            Access.at(0),
            "steps",
            Access.at(0),
            "config",
            "agent_config",
            "mcp_config"
          ],
          ["/etc/mcp.json"]
        )

      assert {:error, %Ecto.Changeset{}} =
               WorkflowBundles.import(user.id, project.id, invalid_bundle)

      # Rejects cross-provider ACP session directive in bundle.
      cross_provider_bundle =
        put_in(bundle, ["workflows", Access.at(0), "name"], "ACP Flow Cross Provider")
        |> put_in(
          [
            "workflows",
            Access.at(0),
            "steps",
            Access.at(1),
            "config",
            "agent_config",
            "provider"
          ],
          "vibe"
        )

      assert {:error, %Ecto.Changeset{} = cross_cs} =
               WorkflowBundles.import(user.id, project.id, cross_provider_bundle)

      assert Enum.any?(
               errors_on(cross_cs).bundle,
               &(&1 =~ "must use the same ACP provider as the destination step")
             )
    end

    test "ExecutionDispatcher, CommandBroadcaster, DaemonReport, and UsageRollups handle acp cleanly" do
      {user, project} = create_user_and_project()

      report_cs =
        DaemonReport.changeset(%{
          daemon_id: Ecto.UUID.generate(),
          capabilities: %{
            "harnesses" => %{"acp" => true},
            "providers" => %{"gemini-neon" => true}
          }
        })

      assert report_cs.valid?

      assert get_field(report_cs, :capabilities) == %{
               "harnesses" => %{"acp" => true},
               "providers" => %{"gemini-neon" => true}
             }

      {:ok, workflow} = Workflows.insert(project, %{name: "ACP Dispatch", user_id: user.id})

      {:ok, step} =
        WorkflowSteps.insert(workflow, %{
          name: "ACP Work",
          step_order: 1,
          step_type: :llm_inference,
          harness: "acp",
          config: %{
            "prompt" => "Do {{ task.title }}",
            "agent_config" => %{
              "provider" => "gemini-neon",
              "model" => "gemini-4-neon",
              "speed_tier" => "fast"
            }
          }
        })

      {:ok, task} =
        Repo.insert(%Task{
          title: "ACP Task",
          user_id: user.id,
          project_id: project.id,
          workflow_id: workflow.id,
          current_step_id: step.id
        })

      task = Sacrum.TestWorkspace.assign_workspace(task, user.id, "/tmp/acp-wt")
      daemon_id = Task.workspace_daemon(task)
      :ok = Phoenix.PubSub.subscribe(Sacrum.PubSub, "daemon:#{daemon_id}")

      {:ok, task_run} =
        Repo.insert(%TaskRun{
          user_id: user.id,
          project_id: project.id,
          task_id: task.id,
          status: :executing,
          started_at: DateTime.utc_now()
        })

      assert {:ok, execution} = ExecutionDispatcher.create_and_dispatch(task, step, task_run)
      assert execution.harness == "acp"
      assert execution.status == "started"

      topic = "daemon:#{daemon_id}"
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "run_step", payload: payload}
      assert payload.id == execution.id
      assert payload.harness == "acp"
      assert payload.prompt == "Do ACP Task"
      assert payload.session == %{mode: "new"}

      assert payload.agent_config == %{
               "provider" => "gemini-neon",
               "model" => "gemini-4-neon",
               "speed_tier" => "fast"
             }

      usage_spec = %{
        type: "usage",
        semantics: "snapshot",
        stream_id: "acp-s0",
        sequence: 1,
        correlation: %{},
        data: %{
          "turn_delta" => %{
            "tokens" => %{
              "input_tokens" => 120,
              "cached_input_tokens" => 30,
              "output_tokens" => 45
            }
          }
        }
      }

      attrs = HarnessDaemonGen.attrs(usage_spec, "acp-run")

      {:ok, log} =
        %SessionLog{
          user_id: user.id,
          project_id: project.id,
          step_execution_id: execution.id
        }
        |> SessionLog.create_changeset(attrs)
        |> Repo.insert()

      rollup = UsageRollups.new() |> UsageRollups.add(log) |> UsageRollups.attrs()
      assert rollup.session_input_tokens == 120
      assert rollup.session_cache_read_input_tokens == 30
      assert rollup.session_output_tokens == 45
      assert rollup.session_total_tokens == 165

      {:ok, completed} =
        execution
        |> StepExecution.update_changeset(%{
          status: "completed",
          model: "gemini-4-neon",
          model_provider: "gemini-neon",
          harness: "acp"
        })
        |> Repo.update()

      assert completed.harness == "acp"
      assert completed.model == "gemini-4-neon"
      assert completed.model_provider == "gemini-neon"
    end

    test "GraphQL WorkflowStepType documents acp harness" do
      type = Absinthe.Schema.lookup_type(SacrumWeb.Graphql.Schema, :workflow_step)
      assert type.fields[:harness].description =~ "acp"
    end
  end

  defp build_step_changeset(:create, step_type, harness, provider) do
    attrs =
      %{
        "name" => "Step",
        "step_type" => step_type,
        "harness" => harness
      }
      |> maybe_put("config", step_config_for(step_type, provider))

    WorkflowStep.create_changeset(%WorkflowStep{}, attrs)
  end

  defp build_step_changeset(:update, step_type, harness, provider) do
    existing_harness = if step_type == "execute", do: nil, else: "codex"

    existing =
      %WorkflowStep{
        name: "Step",
        step_type: String.to_existing_atom(step_type),
        harness: existing_harness
      }

    attrs =
      %{"harness" => harness}
      |> maybe_put("config", step_config_for(step_type, provider))

    WorkflowStep.update_changeset(existing, attrs)
  end

  defp build_acp_llm_changeset(:create, config) do
    WorkflowStep.create_changeset(%WorkflowStep{}, %{
      "name" => "ACP Step",
      "step_type" => "llm_inference",
      "harness" => "acp",
      "config" => config
    })
  end

  defp build_acp_llm_changeset(:update, config) do
    existing =
      %WorkflowStep{}
      |> WorkflowStep.create_changeset(%{
        "name" => "Existing Step",
        "step_type" => "llm_inference",
        "harness" => "codex",
        "config" =>
          Map.put(
            config,
            "agent_config",
            Map.drop(config["agent_config"], ["provider"])
          )
      })
      |> apply_changes()

    updated_config = %{existing.config | agent_config: config["agent_config"]}
    existing = %{existing | config: updated_config}

    WorkflowStep.update_changeset(existing, %{"harness" => "acp"})
  end

  defp step_config_for("llm_inference", nil), do: %{"prompt" => "Do work"}

  defp step_config_for("llm_inference", provider),
    do: %{"prompt" => "Do work", "agent_config" => %{"provider" => provider}}

  defp step_config_for("structured_inference", provider) do
    %{
      "provider" => provider || "openai",
      "model" => "model-1",
      "state" => "check",
      "questions" => @structured_questions
    }
  end

  defp step_config_for("execute", _provider),
    do: %{"script" => "task", "output_schema" => @strict_schema}

  defp step_config_for("route", _provider), do: %{}
  defp step_config_for("wait_children", _provider), do: %{}
  defp step_config_for("human_input", _provider), do: %{}
  defp step_config_for(_null_config_step_type, _provider), do: nil

  defp oracle_step_valid?("execute", harness, _provider), do: is_nil(harness)

  defp oracle_step_valid?("structured_inference", harness, provider) do
    effective_provider = provider || "openai"

    harness in ["codex", "claude", "typesafe"] and
      oracle_provider_matches_harness?(effective_provider, harness)
  end

  defp oracle_step_valid?("llm_inference", "acp", nil), do: false

  defp oracle_step_valid?("llm_inference", harness, provider) do
    harness in ["codex", "claude", "typesafe", "acp"] and
      oracle_provider_matches_harness?(provider, harness)
  end

  defp oracle_step_valid?(_step_type, harness, _provider),
    do: harness in ["codex", "claude", "typesafe", "acp"]

  defp oracle_provider_matches_harness?(provider, harness) do
    case provider do
      p when p in ["openai", "codex"] -> harness == "codex"
      p when p in ["anthropic", "claude"] -> harness == "claude"
      "typesafe" -> harness == "typesafe"
      "acp" -> harness == "acp"
      _custom_or_nil -> true
    end
  end

  defp oracle_normalize_provider(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp oracle_normalize_provider(_), do: nil

  defp oracle_validate_source(:new, _step_id, _sh, _sp, _dh, _dp), do: :ok
  defp oracle_validate_source(_mode, nil, _sh, _sp, _dh, _dp), do: :ok

  defp oracle_validate_source(_mode, _step_id, sh, _sp, dh, _dp) when sh != dh do
    {:error,
     %{path: "$.session.step_id", message: "must use the same harness as the destination step"}}
  end

  defp oracle_validate_source(_mode, _step_id, "acp", sp, "acp", dp) do
    if oracle_normalize_provider(sp) == oracle_normalize_provider(dp) do
      :ok
    else
      {:error,
       %{
         path: "$.session.step_id",
         message: "must use the same ACP provider as the destination step"
       }}
    end
  end

  defp oracle_validate_source(_mode, _step_id, _sh, _sp, _dh, _dp), do: :ok

  defp oracle_resolve_turn(:new, _step_harness, _step_provider, _turn, _source_id, execution_id) do
    {:ok,
     %{
       resume_session_id: nil,
       conversation_root_execution_id: execution_id,
       forked_from_execution_id: nil
     }}
  end

  defp oracle_resolve_turn(_mode, _step_harness, _step_provider, nil, source_id, _execution_id) do
    {:error, {:session_not_found, source_id}}
  end

  defp oracle_resolve_turn(
         _mode,
         step_harness,
         _step_provider,
         %{harness: turn_harness},
         source_id,
         _eid
       )
       when step_harness != turn_harness do
    {:error,
     {:session_harness_mismatch, %{step_id: source_id, bound: turn_harness, step: step_harness}}}
  end

  defp oracle_resolve_turn(mode, "acp", step_provider, turn, source_id, execution_id) do
    turn_provider =
      oracle_normalize_provider(turn.model_provider) ||
        oracle_normalize_provider(turn.config.agent_config["provider"])

    step_norm = oracle_normalize_provider(step_provider)

    if turn_provider == step_norm do
      oracle_continuation(mode, turn, execution_id)
    else
      {:error,
       {:session_provider_mismatch,
        %{step_id: source_id, harness: "acp", bound: turn_provider, step: step_norm}}}
    end
  end

  defp oracle_resolve_turn(mode, _step_harness, _step_provider, turn, _source_id, execution_id) do
    oracle_continuation(mode, turn, execution_id)
  end

  defp oracle_continuation(:resume, turn, _execution_id) do
    {:ok,
     %{
       resume_session_id: turn.native_session_id,
       conversation_root_execution_id: turn.root,
       forked_from_execution_id: nil
     }}
  end

  defp oracle_continuation(:fork, turn, execution_id) do
    {:ok,
     %{
       resume_session_id: turn.native_session_id,
       conversation_root_execution_id: execution_id,
       forked_from_execution_id: turn.id
     }}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp create_user_and_project do
    {:ok, user} =
      Users.insert(%{
        email: "acp-#{System.unique_integer([:positive])}@example.com",
        username: "acp_user_#{System.unique_integer([:positive])}",
        password: "password123"
      })

    {:ok, project} = Projects.insert(user, %{name: "ACP Project"})
    {user, project}
  end
end
