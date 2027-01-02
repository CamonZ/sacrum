defmodule Sacrum.TaskRuns.Evidence do
  @moduledoc """
  What one step execution actually ran with and produced.

  Everything comes from the execution's own row and the artifact versions it
  produced, never from the current workflow, checkout or artifact. A field with
  no value always carries a reason: `:not_applicable` when its step type never
  has one, `:not_recorded` when none was captured.
  """

  alias Sacrum.Orchestrator.Routing.RouteAudit
  alias Sacrum.Repo.Schemas.{ArtifactRevision, StepExecution}
  alias Sacrum.TaskRuns.Redaction

  @unconfigured_types [:stop, :finish]
  @daemon_types [:llm_inference, :structured_inference, :execute]

  @type reason :: :not_applicable | :not_recorded
  @type field(value) :: {:ok, value} | {:unavailable, reason()}

  @type session :: %{
          resume_session_id: String.t() | nil,
          conversation_root_execution_id: String.t(),
          forked_from_execution_id: String.t() | nil
        }

  @type routing :: %{
          mode: String.t(),
          config_version: integer() | nil,
          matched_rule_id: String.t() | nil,
          used_default: boolean() | nil,
          source_execution_id: String.t(),
          destination_type: atom() | nil,
          destination_id: String.t() | nil,
          context: map() | nil,
          session: map() | nil,
          handoff: map() | nil
        }

  @type t :: %{
          redacted: boolean(),
          rendered_config: field(map()),
          session: field(session()),
          native_session_id: field(String.t()),
          routing: field(routing()),
          source_revision: field(String.t()),
          artifacts: field([ArtifactRevision.t()])
        }

  @doc "Step types that a daemon runs."
  @spec daemon_types() :: [atom()]
  def daemon_types, do: @daemon_types

  @spec build(StepExecution.t(), [ArtifactRevision.t()]) :: t()
  def build(%StepExecution{step_type: type} = execution, artifacts) do
    {config, config_redacted?} = execution.config |> json() |> Redaction.redact()
    {routing, routing_redacted?} = execution |> routing() |> Redaction.redact()

    %{
      redacted: config_redacted? or routing_redacted?,
      rendered_config: field(config, type not in @unconfigured_types),
      session: field(session(execution), type == :llm_inference),
      native_session_id: field(execution.native_session_id, type == :llm_inference),
      routing: field(routing, type == :route),
      source_revision: field(execution.source_revision, type in @daemon_types),
      artifacts: field(if(artifacts != [], do: artifacts), true)
    }
  end

  defp field(_value, false), do: {:unavailable, :not_applicable}
  defp field(nil, true), do: {:unavailable, :not_recorded}
  defp field(value, true), do: {:ok, value}

  defp json(nil), do: nil
  defp json(config), do: config |> Jason.encode!() |> Jason.decode!()

  defp session(%{conversation_root_execution_id: nil}), do: nil

  defp session(execution) do
    Map.take(execution, [
      :resume_session_id,
      :conversation_root_execution_id,
      :forked_from_execution_id
    ])
  end

  defp routing(%{step_type: :route} = execution) do
    if RouteAudit.deterministic?(execution) do
      route = execution.context["route"]
      {destination_type, destination_id} = destination(execution.transition_result)

      %{
        mode: route["mode"],
        config_version: route["config_version"],
        matched_rule_id: route["matched_rule_id"],
        used_default: route["used_default"],
        source_execution_id: route["source_execution_id"],
        destination_type: destination_type,
        destination_id: destination_id,
        context: route["context"],
        session: route["session"],
        handoff: execution.handoff
      }
    end
  end

  defp routing(_execution), do: nil

  defp destination(transition_result) do
    case RouteAudit.decode_transition_result(transition_result) do
      {:ok, %{type: :intra_workflow = type, step_id: id}} -> {type, id}
      {:ok, %{type: :inter_workflow = type, workflow_id: id}} -> {type, id}
      {:error, _reason} -> {nil, nil}
    end
  end
end
