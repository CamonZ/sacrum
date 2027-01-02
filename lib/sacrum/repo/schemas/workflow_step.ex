defmodule Sacrum.Repo.Schemas.WorkflowStep do
  use Ecto.Schema
  import Ecto.Changeset
  import PolymorphicEmbed

  alias Sacrum.JsonSchema.Strict
  alias Sacrum.Orchestrator.PersistenceOptions
  alias Sacrum.Repo.Schemas.WorkflowStep.Config

  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @step_types [
    :llm_inference,
    :structured_inference,
    :execute,
    :route,
    :wait_children,
    :human_input,
    :stop,
    :finish
  ]
  @harnesses ~w(codex claude typesafe acp)
  @acp_unsupported_agent_config_keys ~w(
    personality
    verbosity
    permission_mode
    allowed_tools
    disallowed_tools
    mcp_config
    strict_mcp_config
    codex_model_provider
  )

  schema "workflow_steps" do
    field :name, :string
    field :goal, :string
    field :step_order, :integer
    field :harness, :string
    field :step_type, Ecto.Enum, values: @step_types, default: :llm_inference

    polymorphic_embeds_one(:config,
      types: Config.types(),
      use_parent_field_for_type: :step_type,
      on_replace: :update
    )

    field :persistence_options, :map
    field :verbose_daemon_logging, :boolean, default: false

    belongs_to :workflow, Sacrum.Repo.Schemas.Workflow
    belongs_to :project, Sacrum.Repo.Schemas.Project
    belongs_to :user, Sacrum.Repo.Schemas.User

    has_many :transitions, Sacrum.Repo.Schemas.StepTransition, foreign_key: :from_step_id

    timestamps(type: :utc_datetime_usec)
  end

  @update_fields ~w(name goal step_order harness persistence_options)a
  @create_fields [:step_type | @update_fields]

  @spec step_types() :: [atom()]
  def step_types, do: @step_types

  @spec harnesses() :: [String.t()]
  def harnesses, do: @harnesses

  @spec supports_session_routing?(String.t() | nil) :: boolean()
  def supports_session_routing?(harness), do: harness in @harnesses

  @doc """
  Returns the normalized provider configured on a step, config struct, or config
  changeset, or `nil` when unset or blank.
  """
  @spec configured_provider(with_config() | Config.t() | Ecto.Changeset.t() | nil) ::
          String.t() | nil
  def configured_provider(%{config: config}), do: config_provider(config)
  def configured_provider(config), do: config_provider(config)

  @doc """
  Normalizes a provider identifier for case-insensitive comparison.
  Blank strings and non-provider values normalize to `nil`.
  """
  @spec normalize_provider(term()) :: String.t() | nil
  def normalize_provider(provider)
      when is_atom(provider) and not is_nil(provider) and not is_boolean(provider),
      do: provider |> Atom.to_string() |> normalize_provider()

  def normalize_provider(provider) when is_binary(provider) do
    case provider |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  def normalize_provider(_provider), do: nil

  @typedoc "What a daemon must be able to launch for an inference step."
  @type execution_profile :: %{
          operation: String.t(),
          harness: String.t() | nil,
          provider: String.t() | nil,
          model: String.t() | nil,
          configured?: boolean()
        }

  @doc """
  The provider, harness and explicit model a step or execution launches with, or
  nil when it runs no inference.

  A step without a provider uses its harness's built-in one. A nil model leaves
  the choice to the daemon's default for that provider. `configured?` tells
  whether the step names the provider itself.
  """
  @spec execution_profile(t() | Sacrum.Repo.Schemas.StepExecution.t()) ::
          execution_profile() | nil
  def execution_profile(%{step_type: type, config: config} = source)
      when type in [:llm_inference, :structured_inference] do
    configured = configured_provider(source)
    harness = source.harness || builtin_provider_harness(configured || "anthropic")

    %{
      operation: Atom.to_string(type),
      harness: harness,
      provider: configured || harness_provider(harness),
      model: config_model(config),
      configured?: configured != nil
    }
  end

  def execution_profile(_source), do: nil

  defp harness_provider("claude"), do: "anthropic"
  defp harness_provider("codex"), do: "openai"
  defp harness_provider(harness), do: harness

  defp config_model(%Config.StructuredInference{model: model}), do: normalize_model(model)

  # An upstream override takes model names that the built-in provider does not list.
  defp config_model(%Config.LlmInference{agent_config: %{"codex_model_provider" => upstream}})
       when is_binary(upstream),
       do: nil

  defp config_model(%Config.LlmInference{agent_config: %{"model" => model}}),
    do: normalize_model(model)

  defp config_model(_config), do: nil

  defp normalize_model(model) when is_binary(model) do
    case String.trim(model) do
      "" -> nil
      model -> model
    end
  end

  defp normalize_model(_model), do: nil

  @doc """
  Checks whether a session turn from `{source_harness, source_provider}` can be
  resumed or forked by `{dest_harness, dest_provider}`.

  Both sides must support session routing and share the same harness. When the
  harness is `"acp"`, both sides must also share the same normalized provider
  because ACP hosts distinct named agents whose session IDs are not
  interchangeable.
  """
  @spec session_compatibility(
          {String.t() | nil, term()},
          {String.t() | nil, term()}
        ) ::
          :ok
          | {:error, {:harness_unsupported, :source | :destination, String.t() | nil}}
          | {:error, {:harness_mismatch, String.t() | nil, String.t() | nil}}
          | {:error, {:provider_mismatch, String.t() | nil, String.t() | nil}}
  def session_compatibility(
        {source_harness, source_provider},
        {dest_harness, dest_provider}
      ) do
    cond do
      not supports_session_routing?(dest_harness) ->
        {:error, {:harness_unsupported, :destination, dest_harness}}

      not supports_session_routing?(source_harness) ->
        {:error, {:harness_unsupported, :source, source_harness}}

      source_harness != dest_harness ->
        {:error, {:harness_mismatch, source_harness, dest_harness}}

      dest_harness == "acp" ->
        compare_acp_providers(
          normalize_provider(source_provider),
          normalize_provider(dest_provider)
        )

      true ->
        :ok
    end
  end

  defp compare_acp_providers(provider, provider), do: :ok
  defp compare_acp_providers(source, dest), do: {:error, {:provider_mismatch, source, dest}}

  @spec step_type_wire_value(atom() | String.t() | nil) :: String.t() | nil
  def step_type_wire_value(nil), do: nil
  def step_type_wire_value(step_type) when is_atom(step_type), do: Atom.to_string(step_type)
  def step_type_wire_value(step_type), do: step_type

  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(step, attrs) do
    step
    |> cast(attrs, @create_fields)
    |> cast_config(attrs)
    |> validate_harness()
    |> validate_provider_harness()
    |> validate_provider_output_schema()
    |> validate_harness_agent_config()
    |> validate_acp_provider()
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 255)
    |> validate_inclusion(:harness, @harnesses)
    |> validate_persistence_options()
    |> foreign_key_constraint(:workflow_id)
    |> foreign_key_constraint(:project_id)
  end

  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(step, attrs) do
    step
    |> cast(attrs, @update_fields)
    |> validate_step_type_unchanged(attrs)
    |> cast_config(attrs)
    |> validate_harness()
    |> validate_provider_harness()
    |> validate_provider_output_schema()
    |> validate_harness_agent_config()
    |> validate_acp_provider()
    |> validate_length(:name, min: 1, max: 255)
    |> validate_inclusion(:harness, @harnesses)
    |> validate_persistence_options()
  end

  # A step struct, or any map carrying a step config.
  @type with_config :: %{required(:config) => Config.t(), optional(atom()) => term()}

  @doc "Reads `key` from the step's config, or nil when the variant has no such field."
  @spec config_value(with_config(), atom()) :: term()
  def config_value(%{config: config}, key), do: config && Map.get(config, key)

  @doc """
  The JSON Schema a step's output must satisfy: the answers schema derived
  from `questions` for `structured_inference` steps, otherwise the variant's
  `output_schema`.
  """
  @spec output_schema(with_config()) :: map() | nil
  def output_schema(%{config: %Config.StructuredInference{questions: questions}}),
    do: Config.StructuredInference.answers_schema(questions)

  def output_schema(step), do: config_value(step, :output_schema)

  defp output_schema_key(:structured_inference), do: :questions
  defp output_schema_key(_step_type), do: :output_schema

  defp validate_harness(changeset) do
    case {get_field(changeset, :step_type), get_field(changeset, :harness)} do
      {:execute, nil} ->
        changeset

      {:execute, _harness} ->
        add_error(changeset, :harness, "must be null for execute steps")

      {:structured_inference, "acp"} ->
        add_error(changeset, :harness, "is not supported for structured_inference steps")

      _other ->
        validate_required(changeset, [:harness])
    end
  end

  # A step's type is fixed at creation; a different kind of step is a new step.
  defp validate_step_type_unchanged(changeset, attrs) do
    case fetch_attr(attrs, :step_type) do
      {:ok, step_type} -> compare_step_type(changeset, step_type)
      :error -> changeset
    end
  end

  defp compare_step_type(changeset, step_type) do
    case Ecto.Type.cast(__schema__(:type, :step_type), step_type) do
      {:ok, unchanged} when unchanged == changeset.data.step_type ->
        changeset

      {:ok, _changed} ->
        add_error(changeset, :step_type, "cannot be changed; create a new step instead")

      _invalid ->
        add_error(changeset, :step_type, "is invalid")
    end
  end

  # Variant types cast `config` into their embedded schema, with defaults when
  # a new step omits it; null-config types reject any config.
  defp cast_config(changeset, attrs) do
    step_type = get_field(changeset, :step_type)

    case {Config.module(step_type), fetch_attr(attrs, :config)} do
      {nil, {:ok, config}} when not is_nil(config) ->
        add_error(changeset, :config, "must be null for #{step_type} steps")

      {nil, _config} ->
        changeset

      {_module, {:ok, config}} when not is_map(config) ->
        add_error(changeset, :config, "must be an object")

      {module, {:ok, config}} ->
        cast_variant(changeset, module, step_type, config)

      {module, :error} when is_nil(changeset.data.config) ->
        cast_variant(changeset, module, step_type, %{})

      {_module, :error} ->
        changeset
    end
  end

  defp cast_variant(changeset, module, step_type, config) do
    allowed = Enum.map(Config.definition_fields(module), &Atom.to_string/1)

    case config |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in allowed)) do
      [] ->
        # An empty map would leave a new step without a config.
        params = if config == %{}, do: %{"version" => struct(module).version}, else: config

        changeset = %{changeset | params: Map.put(changeset.params || %{}, "config", params)}
        cast_polymorphic_embed(changeset, :config, required: true)

      unknown ->
        key = unknown |> Enum.sort() |> hd()
        add_error(changeset, :config, Config.unsupported_key_error(module, key, step_type))
    end
  end

  defp validate_provider_output_schema(changeset) do
    config = get_field(changeset, :config)

    with schema when is_map(schema) <- config_output_schema(config),
         {:error, message} <- validate_harness_schema(get_field(changeset, :harness), schema) do
      add_config_error(changeset, config, :output_schema, message)
    else
      _valid -> changeset
    end
  end

  defp validate_harness_agent_config(changeset) do
    config = get_field(changeset, :config)

    with "acp" <- get_field(changeset, :harness),
         agent_config when is_map(agent_config) <- config_agent_config(config),
         unsupported when unsupported != [] <- unsupported_acp_agent_config_keys(agent_config) do
      Enum.reduce(unsupported, changeset, fn key, acc ->
        add_config_error(
          acc,
          get_field(acc, :config),
          :agent_config,
          "$.agent_config.#{key}: is not supported for acp harness"
        )
      end)
    else
      _valid -> changeset
    end
  end

  # ACP fronts several named agents, so the step must say which one it runs.
  defp validate_acp_provider(changeset) do
    config = get_field(changeset, :config)

    with :llm_inference <- get_field(changeset, :step_type),
         "acp" <- get_field(changeset, :harness),
         nil <- config_provider(config) do
      add_config_error(
        changeset,
        config,
        :agent_config,
        "$.agent_config.provider: is required for acp harness"
      )
    else
      _valid -> changeset
    end
  end

  defp validate_harness_schema("codex", schema) do
    case Strict.validate(schema) do
      :ok -> :ok
      {:error, reason} -> {:error, "must be Codex strict-compatible: #{reason}"}
    end
  end

  defp validate_harness_schema("claude", schema) do
    if contains_uuid_format?(schema),
      do: {:error, "must be Claude StructuredOutput-compatible: format uuid is not supported"},
      else: :ok
  end

  defp validate_harness_schema("acp", schema) do
    Strict.require_exact_value(
      schema,
      "type",
      "object",
      "must be ACP StructuredOutput-compatible: top-level type must be object"
    )
  end

  defp validate_harness_schema(_harness, _schema), do: :ok

  defp validate_provider_harness(changeset) do
    provider = config_provider(get_field(changeset, :config))
    harness = get_field(changeset, :harness)

    case builtin_provider_harness(provider) do
      expected when is_binary(expected) and not is_nil(harness) and harness != expected ->
        add_error(changeset, :harness, "must be #{expected} when provider is #{provider}")

      _custom_or_matching ->
        changeset
    end
  end

  defp builtin_provider_harness(provider) when provider in ["anthropic", "claude"],
    do: "claude"

  defp builtin_provider_harness(provider) when provider in ["openai", "codex"], do: "codex"
  defp builtin_provider_harness("typesafe"), do: "typesafe"
  defp builtin_provider_harness("acp"), do: "acp"
  defp builtin_provider_harness(_custom_provider), do: nil

  defp contains_uuid_format?(schema) when is_map(schema) do
    Enum.any?(schema, fn
      {key, value} when key in ["format", :format] ->
        uuid_format?(value) or contains_uuid_format?(value)

      {_key, value} ->
        contains_uuid_format?(value)
    end)
  end

  defp contains_uuid_format?(schema) when is_list(schema),
    do: Enum.any?(schema, &contains_uuid_format?/1)

  defp contains_uuid_format?(_schema), do: false

  defp uuid_format?(format) when is_binary(format), do: String.downcase(format) == "uuid"
  defp uuid_format?(_format), do: false

  defp config_output_schema(config) do
    case config do
      %Ecto.Changeset{data: %Config.LlmInference{}, valid?: true} = config ->
        get_field(config, :output_schema)

      %Config.LlmInference{output_schema: schema} ->
        schema

      _config ->
        nil
    end
  end

  defp config_agent_config(%Ecto.Changeset{data: %Config.LlmInference{}} = config),
    do: get_field(config, :agent_config)

  defp config_agent_config(%Config.LlmInference{agent_config: agent_config}),
    do: agent_config

  defp config_agent_config(_config), do: nil

  defp unsupported_acp_agent_config_keys(agent_config) do
    agent_config
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.filter(&(&1 in @acp_unsupported_agent_config_keys))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp config_provider(config) do
    case config do
      %Ecto.Changeset{data: %Config.StructuredInference{}} = config ->
        config |> get_field(:provider) |> normalize_provider()

      %Config.StructuredInference{provider: provider} ->
        normalize_provider(provider)

      other ->
        other |> config_agent_config() |> agent_config_provider()
    end
  end

  defp agent_config_provider(agent_config) when is_map(agent_config) do
    provider = Map.get(agent_config, "provider") || Map.get(agent_config, :provider)
    normalize_provider(provider)
  end

  defp agent_config_provider(_agent_config), do: nil

  defp add_config_error(changeset, config, field, message) do
    invalid_config =
      config
      |> config_changeset()
      |> add_error(field, message)

    changeset
    |> put_change(:config, invalid_config)
    |> Map.put(:valid?, false)
  end

  defp config_changeset(%Ecto.Changeset{} = config), do: config
  defp config_changeset(%Config.LlmInference{} = config), do: Ecto.Changeset.change(config)

  defp fetch_attr(attrs, key) do
    with :error <- Map.fetch(attrs, key), do: Map.fetch(attrs, Atom.to_string(key))
  end

  defp validate_persistence_options(changeset) do
    persistence_options = get_field(changeset, :persistence_options)

    case PersistenceOptions.validate(persistence_options) do
      :ok ->
        changeset
        |> validate_persistence_step_type(persistence_options)
        |> validate_persistence_output_schema(persistence_options)

      {:error, reason} ->
        add_error(changeset, :persistence_options, reason)
    end
  end

  defp validate_persistence_step_type(changeset, persistence_options) do
    if not is_nil(PersistenceOptions.artifact_logical_name(persistence_options)) and
         get_field(changeset, :step_type) in [:finish, :stop] do
      add_error(
        changeset,
        :persistence_options,
        "artifact persistence is not supported for #{get_field(changeset, :step_type)} steps"
      )
    else
      changeset
    end
  end

  defp validate_persistence_output_schema(changeset, persistence_options) do
    if not is_nil(PersistenceOptions.artifact_logical_name(persistence_options)) and
         is_nil(config_field(changeset, output_schema_key(get_field(changeset, :step_type)))) do
      add_error(
        changeset,
        :persistence_options,
        "artifact persistence requires output_schema"
      )
    else
      changeset
    end
  end

  defp config_field(changeset, key) do
    case get_field(changeset, :config) do
      %Ecto.Changeset{} = config -> get_field(config, key)
      nil -> nil
      config -> Map.get(config, key)
    end
  end
end
