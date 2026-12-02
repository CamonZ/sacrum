defmodule Sacrum.Orchestrator.Routing.RouteAudit do
  @moduledoc """
  Canonical persisted shape for a local deterministic route decision.

  `context.route` is the audit record. `transition_result` and `handoff` on
  the StepExecution remain the destination and payload; `context.route.session`
  is the selected decision's session directive, if any. Visit counting and
  restart recovery both read this same context shape.
  """

  import Ecto.Query

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Routing.{RouteConfig, RouteContext, SessionDirective}

  @mode "deterministic"

  @doc """
  Builds the StepExecution context for a committed local route.
  """
  @spec context(map(), map(), map(), map()) :: map()
  def context(provenance, program, route_context, result) do
    route =
      %{
        "mode" => @mode,
        "source_execution_id" => provenance.source_execution.id,
        "config_version" => program.version,
        "matched_rule_id" => result.matched_rule_id,
        "used_default" => result.used_default,
        "context" => audit_context(program, route_context)
      }

    case session(result) do
      nil -> %{"route" => route}
      session -> %{"route" => Map.put(route, "session", SessionDirective.encode(session))}
    end
  end

  @doc "The resolved session directive for the destination of a route decision."
  @spec session(map()) :: SessionDirective.resolved() | nil
  def session(%{session: %{} = session, transition: transition}),
    do: SessionDirective.entry(session, Map.get(transition, :step_id))

  def session(_result), do: nil

  # Predecessor output is not copied wholesale: the audit keeps the task,
  # visit count, and only the output values the rules and handoff templates
  # referenced.
  defp audit_context(program, context) do
    acc =
      context
      |> RouteContext.interpolation_context()
      |> Map.put("previous_output", %{})

    (RouteConfig.output_references(program) ++ RouteConfig.handoff_output_references(program))
    |> Enum.uniq()
    |> Enum.reduce(
      acc,
      fn reference, snapshot ->
        case RouteContext.fetch(context, reference) do
          {:ok, value} -> put_in(snapshot, access_path(reference), value)
          :missing -> snapshot
        end
      end
    )
  end

  defp access_path(reference),
    do: reference |> String.split(".") |> Enum.map(&Access.key(&1, %{}))

  @doc """
  True when a StepExecution is a committed local deterministic route audit.
  """
  @spec deterministic?(term()) :: boolean()
  def deterministic?(%StepExecution{
        context: %{"route" => %{"mode" => @mode, "source_execution_id" => source_id}}
      })
      when is_binary(source_id),
      do: true

  def deterministic?(_execution), do: false

  @doc """
  Current-inclusive visit count for one task and route step.

  Only completed local route audits count. The first local decision is visit 1.
  """
  @spec visit_count(Sacrum.Repo.Schemas.Task.t(), String.t()) :: pos_integer()
  def visit_count(task, route_step_id) when is_binary(route_step_id) do
    query = Repo.StepExecutions.completed_visits(task, route_step_id)

    Repo.aggregate(
      where(query, [e], fragment("?->'route'->>'mode' = ?", e.context, ^@mode)),
      :count
    ) + 1
  end

  @spec transition_result(RouteConfig.target()) :: binary()
  def transition_result(%{type: :intra_workflow, step_id: id}),
    do: Jason.encode!(%{"dest_id" => id, "transition_type" => "intra_workflow"})

  def transition_result(%{type: :inter_workflow, workflow_id: id}),
    do: Jason.encode!(%{"dest_id" => id, "transition_type" => "inter_workflow"})

  @spec decode_transition_result(term()) ::
          {:ok, RouteConfig.target()}
          | {:error, :invalid_transition_result | Jason.DecodeError.t()}
  def decode_transition_result(encoded) when is_binary(encoded) do
    case Jason.decode(encoded) do
      {:ok, %{"dest_id" => id, "transition_type" => "intra_workflow"}} when is_binary(id) ->
        {:ok, %{type: :intra_workflow, step_id: id}}

      {:ok, %{"dest_id" => id, "transition_type" => "inter_workflow"}} when is_binary(id) ->
        {:ok, %{type: :inter_workflow, workflow_id: id}}

      {:ok, _} ->
        {:error, :invalid_transition_result}

      {:error, _} = error ->
        error
    end
  end

  def decode_transition_result(_), do: {:error, :invalid_transition_result}

  @spec extract_session(StepExecution.t()) ::
          {:ok, SessionDirective.resolved() | nil} | {:error, SessionDirective.invalid()}
  def extract_session(%{context: %{"route" => route}}) when is_map(route),
    do: SessionDirective.parse(Map.get(route, "session"))

  def extract_session(_execution), do: {:ok, nil}
end
