defmodule SacrumWeb.Graphql.HistoryErrors do
  @moduledoc "Client-facing errors shared by the cursor-paged history queries."

  alias Sacrum.Accounts.TaskRuns

  @spec translate(result) :: result | {:error, %{message: String.t(), code: String.t()}}
        when result: term()
  def translate({:error, :invalid_limit}) do
    {:error,
     %{
       message: "limit must be between 1 and #{TaskRuns.max_log_history_page_size()}",
       code: "invalid_limit"
     }}
  end

  def translate({:error, :invalid_cursor}),
    do: {:error, %{message: "beforeCursor is invalid", code: "invalid_cursor"}}

  def translate(result), do: result
end
