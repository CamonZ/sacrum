defmodule Sacrum.Orchestrator.ExecutionConfig do
  @moduledoc """
  Renders a workflow step's config into the config a `StepExecution` runs
  with: the same variant and fields, with templates filled in from the
  execution context. `llm_inference` renders its prompt and re-validates its
  verbatim `agent_config` MCP settings, so a stored config that predates the
  write-time check cannot reach a daemon malformed; `human_input` its
  question, keeping its role verbatim; `structured_inference` resolves its state. `execute` strictly
  renders its script and snapshots the complete canonical context, with the
  step's authored `context` merged under `inputs`, for daemon-owned variable
  binding. Other variants are used as configured, and
  null-config step types stay null.
  """

  alias Sacrum.Orchestrator.{PromptRenderer, ScriptRenderer}
  alias Sacrum.Repo.Schemas.WorkflowStep
  alias Sacrum.Repo.Schemas.WorkflowStep.Config
  alias Sacrum.Routing.HandoffTemplate

  @spec render(WorkflowStep.t(), map()) :: {:ok, Config.t()} | {:error, term()}
  def render(%WorkflowStep{config: %Config.LlmInference{} = config} = step, context) do
    with :ok <- Config.McpConfig.validate(config.agent_config),
         {:ok, prompt} <- render_field(step, :prompt, context) do
      {:ok, %{config | prompt: prompt}}
    end
  end

  def render(%WorkflowStep{config: %Config.HumanInput{question: nil} = config}, _context),
    do: {:ok, config}

  def render(%WorkflowStep{config: %Config.HumanInput{} = config} = step, context) do
    with {:ok, question} <- render_field(step, :question, context) do
      {:ok, %{config | question: question}}
    end
  end

  def render(%WorkflowStep{config: %Config.StructuredInference{} = config} = step, context) do
    case HandoffTemplate.resolve_config(%{"state" => config.state}, context, "$") do
      {:ok, %{"state" => state}} ->
        {:ok, %{config | state: state}}

      {:error, error} ->
        {:error, error |> Map.put_new(:stage, :render) |> Map.put(:step_id, step.id)}
    end
  end

  def render(%WorkflowStep{config: %Config.Execute{} = config} = step, context) do
    context = Config.Execute.with_authored_inputs(context, config.context)

    with :ok <- Config.Execute.validate_context(context),
         {:ok, script} <- ScriptRenderer.render(config.script, context) do
      {:ok, %{config | context: context, script: script}}
    else
      {:error, error} ->
        {:error, error |> Map.put_new(:stage, :render) |> Map.put(:step_id, step.id)}
    end
  end

  def render(%WorkflowStep{config: nil}, _context), do: {:ok, nil}
  def render(%WorkflowStep{config: %Config.Route{} = config}, _context), do: {:ok, config}
  def render(%WorkflowStep{config: %Config.WaitChildren{} = config}, _context), do: {:ok, config}

  def render(%WorkflowStep{id: id}, _context),
    do:
      {:error,
       %{
         code: :step_config_render_failed,
         stage: :render,
         step_id: id,
         path: "$.config",
         message: "unsupported step configuration"
       }}

  defp render_field(step, field, context) do
    case PromptRenderer.render(Map.fetch!(step.config, field), context) do
      {:ok, _text} = success ->
        success

      {:error, diagnostic} ->
        {:error,
         Map.merge(diagnostic, %{
           code: :step_config_render_failed,
           step_id: step.id,
           path: "$.#{field}"
         })}
    end
  end
end
