defmodule Sacrum.Orchestrator.PromptRendererTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.PromptRenderer

  property "Liquid observes the legacy prior output coercion across JSON types" do
    scalar = one_of([integer(), float(), string(:alphanumeric), member_of([true, false, nil])])

    json =
      tree(scalar, fn child ->
        one_of([
          list_of(child, max_length: 3),
          map_of(string(:alphanumeric), child, max_length: 3)
        ])
      end)

    check all(value <- json) do
      legacy =
        cond do
          value in [false, nil] -> ""
          is_number(value) or value == true -> to_string(value)
          true -> value
        end

      for source <- [
            "[{{ execution.previous_output }}]",
            "{% if execution.previous_output %}yes{% endif %}",
            "{% if execution.previous_output == empty %}empty{% else %}value{% endif %}"
          ] do
        actual = PromptRenderer.render(source, %{"execution" => %{"previous_output" => value}})

        case legacy_render(source, legacy) do
          {:ok, text} -> assert actual == {:ok, text}
          :unsupported_interpolation -> assert {:error, %{stage: :render}} = actual
        end
      end
    end
  end

  # Solid cannot interpolate nested maps inside lists. The old renderer raised
  # for these JSON values, while the new boundary returns a render diagnostic.
  defp legacy_render(source, output) do
    rendered =
      Solid.render!(Solid.parse!(source), %{"execution" => %{"previous_output" => output}})

    {:ok, IO.iodata_to_binary(rendered)}
  rescue
    Protocol.UndefinedError -> :unsupported_interpolation
  end

  property "Liquid fragments produce either complete text or a diagnostic" do
    fragment =
      one_of([
        string(:printable),
        member_of([
          "{{",
          "}}",
          "{%",
          "%}",
          " if true ",
          " endif ",
          "{{ missing }}",
          "{{ 1 | absent }}"
        ])
      ])

    check all(parts <- list_of(fragment, max_length: 16)) do
      case PromptRenderer.render(Enum.join(parts), %{}) do
        {:ok, text} ->
          assert is_binary(text)

        {:error, %{stage: stage, message: message}} ->
          assert stage in [:parse, :render]
          assert is_binary(message)
      end
    end
  end

  test "a missing previous output stays absent and unrelated false fields stay false" do
    source = "{% if execution.previous_output or execution.flag %}yes{% else %}no{% endif %}"
    assert {:ok, "no"} = PromptRenderer.render(source, %{"execution" => %{"flag" => false}})
  end

  describe "render/2 - undefined variables" do
    test "undefined variable renders as empty" do
      template = "Hello {{ undefined_var }}!"
      context = %{"other" => "value"}

      assert {:ok, "Hello !"} = PromptRenderer.render(template, context)
    end

    test "for loop over undefined collection renders nothing" do
      template = "before {% for item in missing %}- {{ item }}\n{% endfor %}after"
      context = %{}

      assert {:ok, "before after"} = PromptRenderer.render(template, context)
    end

    test "if guard on undefined variable suppresses branch" do
      template = "{% if task.missing %}shown{% else %}hidden{% endif %}"
      context = %{"task" => %{}}

      assert {:ok, "hidden"} = PromptRenderer.render(template, context)
    end
  end

  describe "render/2 - parse errors" do
    test "reports parse and runtime errors without dispatching partial text" do
      assert {:error, %{stage: :parse}} = PromptRenderer.render("{% if unclosed %}", %{})

      assert {:error, %{stage: :render}} =
               PromptRenderer.render("prefix {{ 3 | missing_filter }}", %{})
    end
  end

  test "a nil template renders empty" do
    assert {:ok, ""} = PromptRenderer.render(nil, %{})
  end

  property "plain text is unchanged" do
    check all(source <- string(:printable), not String.contains?(source, ["{{", "{%"])) do
      assert {:ok, ^source} = PromptRenderer.render(source, %{})
    end
  end
end
