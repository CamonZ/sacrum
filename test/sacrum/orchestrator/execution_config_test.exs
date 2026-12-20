defmodule Sacrum.Orchestrator.ExecutionConfigTest do
  use ExUnit.Case, async: true

  use ExUnitProperties

  alias Sacrum.Orchestrator.{ExecutionConfig, PromptContext, PromptRenderer, ScriptRenderer}
  alias Sacrum.Repo.Schemas.WorkflowStep
  alias Sacrum.Repo.Schemas.WorkflowStep.Config

  property "executed output nodes reject collections" do
    check all(
            value <- one_of([list_of(integer()), map_of(string(:alphanumeric), integer())]),
            key <- string(:alphanumeric, min_length: 1)
          ) do
      for node <- ["{{ item }}", "{% echo item %}", "{% cycle item %}"] do
        script = "{% if enabled %}{% for item in values %}" <> node <> "{% endfor %}{% endif %}"
        step = %WorkflowStep{id: key, config: %Config.Execute{script: script}}
        context = %{"enabled" => true, "values" => [value]}

        assert {:error, %{path: "$.script", stage: :render, step_id: ^key, message: message}} =
                 ExecutionConfig.render(step, context)

        assert message =~ "cannot be interpolated"
      end
    end
  end

  property "context strings render exactly once" do
    check all(key <- string(:alphanumeric, min_length: 1)) do
      for node <- ["{{ item }}", "{% echo item %}", "{% cycle item %}"] do
        step = %WorkflowStep{config: %Config.Execute{script: node}}
        literal = "{{ " <> key <> " }}"

        assert {:ok, %{script: ^literal}} =
                 ExecutionConfig.render(step, %{"item" => literal})
      end
    end
  end

  property "blank scripts are rejected" do
    check all(blank <- list_of(member_of([" ", "\t", "\n"]))) do
      assert {:error, %{path: "$.script"}} = ScriptRenderer.render(Enum.join(blank), %{})
    end
  end

  property "context diagnostics identify the invalid array element" do
    check all(index <- integer(0..10)) do
      assert {:error, %{path: path}} =
               Config.Execute.validate_context(%{
                 "items" => List.duplicate(nil, index) ++ [:invalid]
               })

      assert path == "$.context.items[#{index}]"
    end
  end

  property "authored context is merged under inputs and dispatched inputs win" do
    check all(
            authored <- map_of(string(:alphanumeric, min_length: 1), integer(), max_length: 4),
            dispatched <-
              one_of([
                constant(nil),
                map_of(string(:alphanumeric, min_length: 1), integer(), max_length: 4)
              ])
          ) do
      step = %WorkflowStep{config: %Config.Execute{script: "x", context: authored}}
      context = %{"inputs" => dispatched, "task" => %{"title" => "T"}}

      assert {:ok, rendered} = ExecutionConfig.render(step, context)
      assert rendered.context["inputs"] == Map.merge(authored, dispatched || %{})
      assert rendered.context["task"] == %{"title" => "T"}
    end
  end

  test "Solid collection coercion errors remain render diagnostics" do
    assert {:error, %{stage: :render}} =
             ScriptRenderer.render("{% for pair in obj %}{{ pair }}{% endfor %}", %{
               "obj" => %{"a" => %{}}
             })

    assert {:error, %{stage: :render}} =
             ScriptRenderer.render("{{ items | sort_natural }}", %{"items" => [%{}, %{}]})
  end

  test "rejects a missing script and an unsupported config" do
    assert {:error, %{path: "$.script"}} = ScriptRenderer.render(nil, %{})

    assert {:error, %{path: "$.config"}} =
             ExecutionConfig.render(%WorkflowStep{config: %URI{}}, %{})
  end

  test "execute snapshots the entire typed context unchanged and renders only its script" do
    output = %{
      "name" => "example",
      "quantity" => 3,
      "unit_price" => 12,
      "active" => false,
      "nothing" => nil,
      "values" => [3, true, nil],
      "text" => "quote\"\n\\{{ literal.data }}"
    }

    context = %{
      "steps" => %{"prepare" => %{"output" => output}},
      "execution" => %{"previous_output" => output, "run_count" => 2},
      "task" => %{"sections" => %{"context" => ["notes"]}, "code_references" => []},
      "inputs" => %{"empty" => "", "nothing" => nil, "false" => false},
      "workflow" => %{"name" => "Execute"},
      "artifacts" => %{"task" => %{"result" => %{"id" => "artifact-id"}}}
    }

    script =
      "// attempt {{ execution.run_count }}\n" <>
        "transform(execution.previous_output)"

    expected_script =
      "// attempt 2\ntransform(execution.previous_output)"

    config = %Config.Execute{script: script, output_schema: %{"type" => "object"}}
    assert {:ok, rendered} = ExecutionConfig.render(%WorkflowStep{config: config}, context)
    assert rendered.context === context
    assert rendered.script == expected_script
    assert rendered.output_schema == config.output_schema
  end

  test "strict script rendering reports parse, variable, filter, and source interpolation failures" do
    for script <- [
          "{% if task.title %}",
          "{{ missing.variable }}",
          "{{ task.title | nonexistent }}",
          "{% if false %}input{% endif %}"
        ] do
      assert {:error, %{code: :step_config_render_failed, path: "$.script", message: message}} =
               ScriptRenderer.render(script, %{"task" => %{"title" => "Task"}})

      assert is_binary(message) and message != ""
    end

    for output <- [%{"total" => 36}, [36]] do
      for template <- [
            "{{ value }}",
            "{% echo value %}",
            "{% cycle value %}",
            "{% if false %}ok{% elsif true %}{{ value }}{% endif %}"
          ] do
        assert {:error, %{path: "$.script", message: message}} =
                 ScriptRenderer.render(template, %{"value" => output})

        assert message =~ "available in context"
      end
    end

    assert {:ok, "1;2;"} =
             ScriptRenderer.render("{% for value in values %}{{ value }};{% endfor %}", %{
               "values" => [1, 2]
             })

    assert {:ok, "Task"} =
             ScriptRenderer.render("{% echo task.title %}", %{"task" => %{"title" => "Task"}})

    assert {:ok, "36"} = ScriptRenderer.render("{% cycle number %}", %{"number" => 36})
    assert {:error, %{stage: :parse}} = PromptRenderer.render("{% if task.title %}", %{})
    assert {:ok, ""} = PromptRenderer.render("{{ missing.variable }}", %{})
  end

  test "prompt diagnostics identify the failing workflow step and config field" do
    for {field, config} <- [
          {"prompt", %Config.LlmInference{prompt: "{% if true %}"}},
          {"question", %Config.HumanInput{question: "{% if true %}"}}
        ] do
      step = %WorkflowStep{id: Ecto.UUID.generate(), config: config}
      assert {:error, diagnostic} = ExecutionConfig.render(step, %{})
      assert %{code: :step_config_render_failed, stage: :parse} = diagnostic
      assert diagnostic.path == "$.#{field}"
      assert diagnostic.step_id == step.id
    end
  end

  test "typed previous output distinguishes missing from JSON null and scalars for any consumer" do
    for output <- [nil, false, true, 36, 1.5, [], %{}] do
      context = PromptContext.build_execution_context(%{previous: %{output: output}})
      assert Map.fetch!(context, "previous_output") == output
      config = %Config.StructuredInference{state: "{{ execution.previous_output }}"}

      assert {:ok, rendered} =
               ExecutionConfig.render(%WorkflowStep{config: config}, %{"execution" => context})

      assert rendered.state == output
    end

    refute Map.has_key?(PromptContext.build_execution_context(%{}), "previous_output")
  end

  test "large, deep, and wide contexts and rendered scripts are accepted" do
    config = %Config.Execute{script: "transform(execution.previous_output)", output_schema: %{}}

    for value <- [
          Enum.to_list(1..4097),
          String.duplicate("x", 1_048_577),
          Enum.reduce(1..33, nil, fn _, value -> [value] end)
        ] do
      context = %{"value" => value}

      assert {:ok, %Config.Execute{context: ^context}} =
               ExecutionConfig.render(%WorkflowStep{config: config}, context)
    end

    script = String.duplicate("x", 262_145)
    assert {:ok, ^script} = ScriptRenderer.render("{{ value }}", %{"value" => script})
  end

  test "context rejects non-JSON roots, keys, and values with precise paths" do
    for value <- [nil, false, [], ""] do
      assert {:error, %{path: "$.context", message: "must be a JSON object"}} =
               Config.Execute.validate_context(value)
    end

    assert {:error, %{path: "$.context", message: "must use string keys"}} =
             Config.Execute.validate_context(%{unexpected: 1})

    for value <- [:unexpected, self(), %URI{path: "/private"}] do
      assert {:error, %{path: "$.context.value"}} =
               Config.Execute.validate_context(%{"value" => value})
    end

    key = "items.with.\"quotes\""

    assert {:error, %{path: path, message: "must contain only JSON values"}} =
             Config.Execute.validate_context(%{key => [1, :unexpected]})

    assert path == "$.context[#{inspect(key)}][1]"
  end
end
