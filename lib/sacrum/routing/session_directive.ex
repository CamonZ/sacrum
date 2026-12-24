defmodule Sacrum.Routing.SessionDirective do
  @moduledoc """
  How a path into an `llm_inference` step enters a provider conversation:
  `session {mode: new | resume | resume_or_new | fork, step_id?}`.

  Route decisions and step transitions carry the same directive. `step_id`
  names the step whose conversation is resumed or forked and defaults to the
  destination; it is not allowed with `new`. The step it names must be an
  `llm_inference` step of the destination's workflow on the destination's
  harness (and, for `acp`, the same configured provider).

  This module owns the shape and those step rules; which destinations a
  carrier may point a directive at is checked by the carrier's validator.
  """

  alias Sacrum.Repo.Schemas.WorkflowStep

  @enforce_keys [:mode]
  defstruct [:mode, :step_id, :task_run_id]

  @type resolved :: %__MODULE__{
          mode: :new | :resume | :resume_or_new | :fork,
          step_id: Ecto.UUID.t() | nil,
          task_run_id: Ecto.UUID.t() | nil
        }
  @type t ::
          %{mode: :new, step_id: nil}
          | %{mode: :resume | :resume_or_new | :fork, step_id: String.t() | nil}
  @type error :: %{path: String.t(), message: String.t()}

  @modes %{"new" => :new, "resume" => :resume, "resume_or_new" => :resume_or_new, "fork" => :fork}

  @doc "Decodes a JSON directive, reporting errors under `path`."
  @spec decode(term(), String.t()) :: {:ok, t()} | {:error, error()}
  def decode(session, path) when is_map(session) do
    with :ok <- validate_keys(session, path),
         {:ok, mode} <- decode_mode(Map.fetch!(session, "mode"), "#{path}.mode") do
      decode_step(mode, Map.fetch(session, "step_id"), "#{path}.step_id")
    end
  end

  def decode(_session, path), do: {:error, error(path, "must be an object")}

  @type invalid :: {:invalid_session_directive, error()}

  @doc "Resolves the optional authored source against the edge destination."
  @spec from_edge(term(), Ecto.UUID.t()) :: {:ok, resolved() | nil} | {:error, invalid()}
  def from_edge(nil, _destination), do: {:ok, nil}

  def from_edge(session, destination) do
    case decode(session, "$.session") do
      {:ok, directive} ->
        {:ok, entry(directive, destination)}

      {:error, reason} ->
        {:error, {:invalid_session_directive, reason}}
    end
  end

  @doc "Parses a dispatch directive. Continuations must already name their source."
  @spec parse(term()) :: {:ok, resolved() | nil} | {:error, invalid()}
  def parse(nil), do: {:ok, nil}

  def parse(%__MODULE__{mode: mode} = directive)
      when mode in [:new, :resume, :resume_or_new, :fork] do
    mode
    |> decode_step(optional(directive.step_id), "$.session.step_id")
    |> dispatch_directive(optional(directive.task_run_id))
  end

  def parse(%__MODULE__{}),
    do:
      {:error,
       {:invalid_session_directive, error("$.session.mode", "must be new, resume, or fork")}}

  def parse(session) when is_map(session) do
    session
    |> Map.delete("task_run_id")
    |> decode("$.session")
    |> dispatch_directive(Map.fetch(session, "task_run_id"))
  end

  def parse(_session),
    do: {:error, {:invalid_session_directive, error("$.session", "must be an object")}}

  defp optional(nil), do: :error
  defp optional(value), do: {:ok, value}

  defp dispatch_directive(decoded, run_id_field) do
    with {:ok, directive} <- decoded,
         :ok <- require_source(directive),
         {:ok, run_id} <- decode_run_id(directive.mode, run_id_field) do
      {:ok, struct!(__MODULE__, Map.put(directive, :task_run_id, run_id))}
    else
      {:error, reason} -> {:error, {:invalid_session_directive, reason}}
    end
  end

  defp require_source(%{mode: mode, step_id: nil}) when mode in [:resume, :resume_or_new, :fork],
    do: {:error, error("$.session.step_id", "is required")}

  defp require_source(_directive), do: :ok

  defp decode_run_id(_mode, :error), do: {:ok, nil}

  defp decode_run_id(:new, _value),
    do: {:error, error("$.session.task_run_id", "is not allowed with mode new")}

  defp decode_run_id(_mode, {:ok, value}) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, error("$.session.task_run_id", "must be a UUID")}
    end
  end

  @doc "The persisted JSON form of a decoded directive."
  @spec encode(t() | resolved() | nil) :: map() | nil
  def encode(nil), do: nil

  def encode(%__MODULE__{task_run_id: run_id} = directive) when not is_nil(run_id),
    do: Map.put(encode(%{directive | task_run_id: nil}), "task_run_id", run_id)

  def encode(%{mode: mode, step_id: nil}), do: %{"mode" => Atom.to_string(mode)}

  def encode(%{mode: mode, step_id: step_id}),
    do: %{"mode" => Atom.to_string(mode), "step_id" => step_id}

  @doc "Resolves an authored directive against its destination step."
  @spec entry(t(), String.t()) :: resolved()
  def entry(%{mode: :new}, _destination), do: %__MODULE__{mode: :new}

  def entry(%{mode: mode, step_id: source}, destination),
    do: %__MODULE__{mode: mode, step_id: source || destination}

  @doc """
  Checks the step a resume or fork names against the `destination` step.
  `steps` maps step ids to the workflow steps that may be referenced.
  """
  @spec validate_source(t(), WorkflowStep.t(), String.t(), map()) :: :ok | {:error, error()}
  def validate_source(%{mode: :new}, _destination, _path, _steps), do: :ok

  def validate_source(%{step_id: nil}, destination, path, _steps) do
    validate_session_harness(destination.harness, path)
  end

  def validate_source(%{step_id: step_id}, destination, path, steps) do
    case Map.get(steps, step_id) do
      %{step_type: :llm_inference, workflow_id: workflow_id} = source
      when workflow_id == destination.workflow_id ->
        validate_pair(source, destination, path)

      _step ->
        {:error, error("#{path}.step_id", "must be an llm_inference step in this workflow")}
    end
  end

  defp validate_pair(source, destination, path) do
    source_pair = {source.harness, WorkflowStep.configured_provider(source)}
    dest_pair = {destination.harness, WorkflowStep.configured_provider(destination)}

    case WorkflowStep.session_compatibility(source_pair, dest_pair) do
      :ok ->
        :ok

      {:error, {:harness_unsupported, :destination, harness}} ->
        {:error, error(path, "resume and fork are not supported for #{harness} harness")}

      {:error, {:harness_unsupported, :source, harness}} ->
        {:error,
         error("#{path}.step_id", "resume and fork are not supported for #{harness} harness")}

      {:error, {:harness_mismatch, _source_harness, _dest_harness}} ->
        {:error, error("#{path}.step_id", "must use the same harness as the destination step")}

      {:error, {:provider_mismatch, _source_provider, _dest_provider}} ->
        {:error,
         error("#{path}.step_id", "must use the same ACP provider as the destination step")}
    end
  end

  @doc """
  Checks a directive whose destination is not known when it is authored: a
  resume or fork must name an `llm_inference` step of `workflow_id`, and its
  harness is checked when the destination is dispatched.
  """
  @spec validate_workflow_source(t(), String.t(), String.t(), map()) :: :ok | {:error, error()}
  def validate_workflow_source(%{mode: :new}, _workflow_id, _path, _steps), do: :ok

  def validate_workflow_source(%{step_id: nil}, _workflow_id, path, _steps),
    do: {:error, error("#{path}.step_id", "is required with mode resume or fork")}

  def validate_workflow_source(%{step_id: step_id}, workflow_id, path, steps) do
    case Map.get(steps, step_id) do
      %{step_type: :llm_inference, workflow_id: ^workflow_id, harness: harness} ->
        validate_session_harness(harness, "#{path}.step_id")

      _step ->
        {:error, error("#{path}.step_id", "must be an llm_inference step in this workflow")}
    end
  end

  defp validate_session_harness(harness, path) do
    if WorkflowStep.supports_session_routing?(harness) do
      :ok
    else
      {:error, error(path, "resume and fork are not supported for #{harness} harness")}
    end
  end

  defp validate_keys(session, path) do
    keys = Map.keys(session)

    cond do
      Enum.any?(keys, &(not is_binary(&1))) -> {:error, error(path, "must use string keys")}
      "mode" not in keys -> {:error, error("#{path}.mode", "is required")}
      (unknown = keys -- ["mode", "step_id"]) != [] -> unknown_key(unknown, path)
      true -> :ok
    end
  end

  defp unknown_key([key | _keys], path), do: {:error, error("#{path}.#{key}", "is not allowed")}

  defp decode_mode(mode, path) do
    case Map.fetch(@modes, mode) do
      {:ok, mode} -> {:ok, mode}
      :error -> {:error, error(path, "must be new, resume, or fork")}
    end
  end

  defp decode_step(mode, :error, _path), do: {:ok, %{mode: mode, step_id: nil}}

  defp decode_step(:new, {:ok, _step_id}, path),
    do: {:error, error(path, "is not allowed with mode new")}

  defp decode_step(mode, {:ok, step_id}, path) when is_binary(step_id) do
    case Ecto.UUID.cast(step_id) do
      {:ok, step_id} -> {:ok, %{mode: mode, step_id: step_id}}
      :error -> {:error, error(path, "must be a UUID")}
    end
  end

  defp decode_step(_mode, {:ok, _step_id}, path), do: {:error, error(path, "must be a UUID")}

  defp error(path, message), do: %{path: path, message: message}
end
