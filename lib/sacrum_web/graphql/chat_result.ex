defmodule SacrumWeb.Graphql.ChatResult do
  @moduledoc "Formats results for machine-scoped chat and review thread fields."

  alias Sacrum.Repo.WriteError

  @move_blockers %{
    project_links:
      "Chats in this group link tasks or gates of the source project; clear them before moving",
    review_threads: "Chats in this group have review threads, which cannot move between projects"
  }

  @type move_blocker :: {:project_links | :review_threads, [String.t()]}

  @spec format(
          {:ok, map()}
          | {:error,
             :invalid_payload | :not_found | :not_root | move_blocker() | Ecto.Changeset.t()},
          String.t()
        ) ::
          {:ok, map()}
          | {:error,
             %{
               required(:message) => String.t(),
               required(:code) => String.t(),
               optional(:chat_ids) => [String.t()]
             }}
  def format({:ok, %{status: status} = write}, _resource) when is_atom(status),
    do: {:ok, %{write | status: Atom.to_string(status)}}

  def format({:ok, _} = result, _resource), do: result

  def format({:error, %Ecto.Changeset{} = changeset}, resource),
    do: format({:error, WriteError.from_changeset(changeset)}, resource)

  def format({:error, :invalid_payload}, resource),
    do: {:error, %{message: "Invalid #{resource} input", code: "invalid_payload"}}

  def format({:error, :not_found}, resource),
    do:
      {:error,
       %{message: "#{String.capitalize(resource)} or its scope was not found", code: "not_found"}}

  def format({:error, :not_root}, resource),
    do:
      {:error,
       %{
         message: "#{String.capitalize(resource)} has a parent chat; move its root chat instead",
         code: "not_root"
       }}

  def format({:error, {reason, chat_ids}}, _resource) when is_map_key(@move_blockers, reason),
    do:
      {:error,
       %{
         message: Map.fetch!(@move_blockers, reason),
         code: Atom.to_string(reason),
         chat_ids: chat_ids
       }}
end
