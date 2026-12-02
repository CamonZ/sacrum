defmodule Sacrum.Orchestrator.PromptContextPureTest do
  use ExUnit.Case, async: true

  use ExUnitProperties

  alias Sacrum.Orchestrator.PromptContext
  alias Sacrum.Repo.Schemas.{CodeRef, Task, TaskSection, Workflow, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.Execute

  property "typed snapshots normalize nested keys, preserve JSON values, and expose only scoped ids" do
    scalar = one_of([constant(nil), boolean(), integer(), float(), string(:printable)])

    json =
      tree(scalar, fn value ->
        one_of([
          list_of(value, max_length: 3),
          map_of(string(:alphanumeric), value, max_length: 3)
        ])
      end)

    check all(output <- json, name <- string(:alphanumeric, min_length: 1)) do
      workflow = %Workflow{name: "Review", workflow_steps: [%WorkflowStep{}]}
      task = %Task{workflow: workflow}
      timestamp = ~U[2025-02-01 12:00:00Z]
      nested = [%{at: timestamp, value: output}]
      data = %{previous: %{output: output}, inputs: %{items: nested}, handoff: nested}
      identity = %{id: "artifact-id", logical_name: name, body: "private"}

      identities = %{
        task: [identity],
        project: [],
        task_run: [identity],
        step_history: [[identity]]
      }

      context = PromptContext.build(task, data, %WorkflowStep{}, identities)
      expected = %{name => %{"id" => identity.id}}

      assert context["artifacts"] == %{
               "task" => expected,
               "project" => %{},
               "task_run" => expected,
               "step_execution" => %{"history" => [expected]}
             }

      assert Map.fetch!(context["execution"], "previous_output") === output

      assert context["inputs"]["items"] == [
               %{"at" => DateTime.to_iso8601(timestamp), "value" => output}
             ]

      assert context["execution"]["handoff"] == context["inputs"]["items"]
      assert context["workflow"]["name"] == workflow.name
      assert context["workflow"]["total_steps"] == 1
      assert all_keys_are_strings(context)
      assert :ok == Execute.validate_context(context)
    end
  end

  test "unsupported structs stay opaque and fail validation at the original path" do
    unsupported = %URI{path: "/internal"}
    context = PromptContext.build(%Task{}, %{inputs: %{items: [unsupported]}}, nil, %{})
    assert context["inputs"]["items"] == [unsupported]
    assert {:error, %{path: "$.context.inputs.items[0]"}} = Execute.validate_context(context)
  end

  property "only completions replace a named step's output across retries" do
    command =
      tuple({
        member_of(["review", "implement"]),
        member_of(~w(started completed failed cancelled waiting)),
        one_of([constant(nil), boolean(), integer()])
      })

    check all(commands <- list_of(command, min_length: 1, max_length: 20)) do
      Enum.reduce(commands, {[], %{}}, fn {step, status, value}, {history, model} ->
        entry = %{step_name: step, status: status, typed_output: value}
        history = [entry | history]

        model =
          if status == "completed", do: Map.put(model, step, %{"output" => value}), else: model

        context = PromptContext.build(%Task{}, %{history: history}, nil, %{})
        assert context["steps"] === model
        {history, model}
      end)
    end
  end

  property "task projection groups ordered sections and normalizes optional references" do
    section_names = [
      {"testing_criterion", "testing_criteria"},
      {"constraint", "constraints"},
      {"goal", "goals"},
      {"anti_pattern", "anti_patterns"},
      {"assumption", "assumptions"},
      {"checklist_item", "checklist_items"},
      {"context", "context"},
      {"current_behavior", "current_behavior"},
      {"desired_behavior", "desired_behavior"},
      {"failure_test", "failure_tests"},
      {"custom", "custom"}
    ]

    text = one_of([constant(nil), string(:alphanumeric)])
    line = one_of([constant(nil), positive_integer()])

    task_attrs =
      fixed_map(%{
        id: constant("id"),
        title: text,
        description: text,
        level: text,
        worktree: text,
        tags: one_of([constant(nil), list_of(string(:alphanumeric), max_length: 3)])
      })

    reference =
      fixed_map(%{path: text, name: text, description: text, line_start: line, line_end: line})

    check all(
            attrs <- task_attrs,
            sections <-
              list_of(tuple({member_of(section_names), string(:printable)}), max_length: 12),
            refs <- list_of(reference, max_length: 5),
            sections_loaded? <- boolean(),
            refs_loaded? <- boolean()
          ) do
      task = struct!(Task, attrs)

      entries =
        for {{kind, _}, content} <- sections,
            do: %TaskSection{section_type: kind, content: content}

      task = %{
        task
        | sections: if(sections_loaded?, do: entries, else: task.sections),
          code_refs:
            if(refs_loaded?, do: Enum.map(refs, &struct!(CodeRef, &1)), else: task.code_refs)
      }

      grouped =
        Enum.group_by(
          if(sections_loaded?, do: sections, else: []),
          fn {{_, key}, _} -> key end,
          &elem(&1, 1)
        )

      expected_refs =
        for ref <- refs, refs_loaded? do
          Map.reject(
            %{
              "path" => ref.path || "",
              "line_start" => ref.line_start,
              "line_end" => ref.line_end,
              "name" => ref.name || "",
              "description" => ref.description || ""
            },
            fn {_, v} -> is_nil(v) end
          )
        end

      context = PromptContext.build_task_context(task)

      assert context ==
               Map.merge(grouped, %{
                 "id" => "id",
                 "title" => attrs.title || "",
                 "description" => attrs.description || "",
                 "level" => attrs.level || "",
                 "worktree" => attrs.worktree || "",
                 "tags" => attrs.tags || [],
                 "code_refs" => expected_refs
               })

      assert :ok == Execute.validate_context(context)
    end
  end

  property "execution projection distinguishes missing fields from JSON null and false" do
    count = one_of([constant(nil), non_negative_integer()])
    value = member_of([nil, false, true, 0, "output"])

    check all(
            runs <- count,
            completed <- count,
            failed <- count,
            duration <- count,
            previous? <- boolean(),
            output <- value,
            history <-
              list_of(
                tuple({member_of(["ok", nil]), member_of(["completed", nil]), value, count}),
                max_length: 8
              )
          ) do
      rows =
        for {name, status, result, ms} <- history,
            do: %{step_name: name, status: status, output: result, duration_ms: ms}

      data = %{
        history: rows,
        run_count: runs,
        completed_count: completed,
        failed_count: failed,
        duration_ms: duration
      }

      data = if previous?, do: Map.put(data, :previous, %{output: output}), else: data

      expected_rows =
        for {name, status, result, ms} <- history do
          Map.reject(
            %{
              "step_name" => name || "",
              "status" => status || "",
              "output" => if(is_nil(result), do: "", else: result),
              "duration_ms" => ms
            },
            fn {_, v} -> is_nil(v) end
          )
        end

      expected = %{
        "run_count" => runs || 0,
        "completed_count" => completed || 0,
        "failed_count" => failed || 0,
        "history" => expected_rows
      }

      expected = if previous?, do: Map.put(expected, "previous_output", output), else: expected
      expected = if duration, do: Map.put(expected, "duration_ms", duration), else: expected
      assert PromptContext.build_execution_context(data) === expected
    end
  end

  test "non-map execution data and absent steps yield empty contexts" do
    for value <- [nil, "invalid"], do: assert(PromptContext.build_execution_context(value) == %{})
    assert PromptContext.build_workflow_context(nil, %Task{}) == %{}
  end

  property "workflow metadata follows the step and counts loaded siblings of the same workflow" do
    text = one_of([constant(nil), string(:alphanumeric)])

    check all(
            name <- text,
            goal <- text,
            schema <- member_of([nil, %{"type" => "object"}]),
            count <- integer(1..5)
          ) do
      task_workflow = %Workflow{
        id: "assigned",
        name: "Assigned",
        workflow_steps: List.duplicate(%WorkflowStep{}, count)
      }

      step_workflow = %Workflow{id: "assigned", name: "Step"}
      loaded_step = %{step_workflow | workflow_steps: [%WorkflowStep{}, %WorkflowStep{}]}

      for {task_assoc, assigned_count} <- [
            {nil, 0},
            {%Task{}.workflow, 0},
            {task_workflow, count}
          ],
          {step_assoc, label, expected_count} <- [
            {nil, nil, assigned_count},
            {%WorkflowStep{}.workflow, nil, assigned_count},
            {step_workflow, "Step", assigned_count},
            {loaded_step, "Step", 2},
            {%{step_workflow | id: "different"}, "Step", 0}
          ] do
        step = %WorkflowStep{
          name: name,
          goal: goal,
          workflow: step_assoc,
          config: %Execute{output_schema: schema}
        }

        result = PromptContext.build_workflow_context(step, %Task{workflow: task_assoc})
        label = label || if(assigned_count > 0, do: "Assigned")

        if label do
          expected = %{
            "name" => label,
            "current_step" => name || "",
            "current_step_goal" => goal || "",
            "step_count" => expected_count,
            "total_steps" => expected_count
          }

          assert result ==
                   if(schema, do: Map.put(expected, "output_schema", schema), else: expected)
        else
          assert result == %{}
        end
      end
    end
  end

  defp all_keys_are_strings(map) when is_map(map) do
    Enum.all?(map, fn {key, value} ->
      is_binary(key) && all_keys_are_strings(value)
    end)
  end

  defp all_keys_are_strings(list) when is_list(list) do
    Enum.all?(list, &all_keys_are_strings/1)
  end

  defp all_keys_are_strings(_), do: true
end
