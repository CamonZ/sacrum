defmodule Sacrum.Orchestrator.PromptRendererTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Sacrum.Orchestrator.PromptRenderer

  property "renders scalar prior output with the historical Liquid coercions" do
    check all(value <- one_of([integer(), string(:alphanumeric), member_of([true, false, nil])])) do
      expected = if value in [false, nil], do: "", else: to_string(value)

      assert PromptRenderer.render("[{{ execution.previous_output }}]", %{
               "execution" => %{"previous_output" => value}
             }) == {:ok, "[#{expected}]"}
    end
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
    test "malformed Liquid syntax logs warning and returns raw template" do
      template = "{% if unclosed %}"
      context = %{}

      assert capture_log(fn ->
               assert {:ok, ^template} = PromptRenderer.render(template, context)
             end) =~ "Solid parse error"
    end
  end

  describe "render/2 - edge cases" do
    test "nil template returns empty string" do
      assert {:ok, result} = PromptRenderer.render(nil, %{})
      assert result == ""
    end

    test "empty string template returns empty string" do
      assert {:ok, result} = PromptRenderer.render("", %{})
      assert result == ""
    end

    test "template with only whitespace" do
      template = "   \n\t   "
      context = %{}

      assert {:ok, result} = PromptRenderer.render(template, context)
      assert result == template
    end

    test "empty context map" do
      template = "Plain text"
      context = %{}

      assert {:ok, result} = PromptRenderer.render(template, context)
      assert result == template
    end
  end
end
